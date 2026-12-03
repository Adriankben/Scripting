#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Removes sIDHistory from the Active Directory accounts you specify.

.DESCRIPTION
    Only the accounts you enter are touched. If -Identity is not supplied, the
    script prompts for username(s). For each account the script:
      1. Reads its sIDHistory and labels each value by risk.
      2. Writes a pre-change backup CSV (the run aborts if this fails).
      3. Removes the values, re-reads the account from the same domain controller
         to verify, and writes a results CSV.
    Supports -WhatIf and -Confirm (ConfirmImpact = High).

    Written for locked-down corporate endpoints: Windows PowerShell 5.1,
    Set-StrictMode, and no direct .NET constructor or static method calls
    (keeps it compatible with Constrained Language Mode under AppLocker/WDAC).
    If your execution policy is AllSigned, sign the script before use.

    Risk labels (informational):
      Critical  SID from the account's own domain, a privileged RID (500, 512, 519...)
                or a privileged BUILTIN group. Possible SID-History injection
                (MITRE ATT&CK T1134.005): keep the backup CSV as evidence.
      High      Well-known/BUILTIN SID or a value that is not a valid SID.
      Medium    SID from another domain in this forest or a trusted domain.
      Low       SID from a domain that no longer exists or is not trusted.

    WARNING: Removal cannot be undone with normal tools. Make sure resources are
    ACL'd to the accounts' current SIDs before removing Medium/Low values.

.PARAMETER Identity
    One or more accounts, by sAMAccountName (computers end in $) or objectGUID.
    Accepts pipeline input. If omitted, the script prompts for username(s).

.PARAMETER Server
    Domain controller to use. Defaults to the PDC emulator.

.PARAMETER Credential
    Optional alternate credential.

.PARAMETER OutputDirectory
    Existing folder for the CSV files. Defaults to the current folder.

.EXAMPLE
    .\Remove-AccountSIDHistory.ps1
    Prompts for username(s), then removes their sIDHistory (with confirmation).

.EXAMPLE
    .\Remove-AccountSIDHistory.ps1 -Identity jsmith, svc-backup -WhatIf
    Preview what would be removed from two accounts.

.EXAMPLE
    Get-Content .\accounts.txt | .\Remove-AccountSIDHistory.ps1 -Confirm:$false
    Remove sIDHistory from every account listed in a text file, one per line.

.NOTES
    Requires the RSAT Active Directory module and write access to the sIDHistory
    attribute on the target accounts.
    Exit codes: 0 = success, 1 = fatal error, account not found, or removal failed.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [Alias('SamAccountName')]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[^"/\\\[\]:;|=,+*?<>@\x00-\x1F]{1,256}$')]
    [string[]]$Identity,

    [ValidatePattern('^[A-Za-z0-9](?:[A-Za-z0-9\-\.]{0,252})(?::\d{1,5})?$')]
    [string]$Server,

    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential,

    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Container)) { throw "OutputDirectory '$_' does not exist or is not a folder." }
        $true
    })]
    [string]$OutputDirectory = (Get-Location).ProviderPath
)

begin {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # Constants
    $IdentityPattern = '^[^"/\\\[\]:;|=,+*?<>@\x00-\x1F]{1,256}$'
    $GuidPattern     = '^\{?[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$'
    $SidPattern      = '^S-1-\d{1,13}(?:-\d{1,10}){1,15}$'
    $DomainSidRegex  = '^(S-1-5-21-\d{1,10}-\d{1,10}-\d{1,10})-(\d{1,10})$'
    $PrivilegedDomainRids  = @(498, 500, 502, 512, 516, 517, 518, 519, 520, 521, 526, 527)
    $PrivilegedBuiltinRids = @(544, 548, 549, 550, 551)
    $Properties = @('sIDHistory', 'objectSid', 'sAMAccountName')

    $inputIds = @()

    #region Helpers (no .NET constructors/static calls; arrays always wrapped with @())
    function Get-PropValue {
        param([Parameter(Mandatory)]$InputObject, [Parameter(Mandatory)][string]$Name)
        $p = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $p) { return $p.Value }
        return $null
    }

    # Converts a binary SID to string form using plain arithmetic.
    function ConvertFrom-SidBytes {
        param([byte[]]$Bytes)
        if ($null -eq $Bytes -or $Bytes.Length -lt 8) { return $null }
        $subCount = [int]$Bytes[1]
        if ($Bytes.Length -lt (8 + 4 * $subCount)) { return $null }
        $authority = [long]0
        for ($i = 2; $i -le 7; $i++) { $authority = ($authority * 256) + [long]$Bytes[$i] }
        $parts = @('S', [string]$Bytes[0], [string]$authority)
        for ($j = 0; $j -lt $subCount; $j++) {
            $o = 8 + (4 * $j)
            $v = [long]$Bytes[$o] + ([long]$Bytes[$o + 1] * 256) + ([long]$Bytes[$o + 2] * 65536) + ([long]$Bytes[$o + 3] * 16777216)
            $parts += [string]$v
        }
        return ($parts -join '-')
    }

    function ConvertTo-SidString {
        param($Value)
        if ($null -eq $Value) { return $null }
        if ($Value -is [byte[]]) { return ConvertFrom-SidBytes -Bytes $Value }
        return [string]$Value   # SecurityIdentifier.ToString() returns the S-1-... form
    }

    # Always returns an array (possibly empty); callers still wrap with @() because
    # PowerShell unrolls single-element arrays on return.
    function Get-SidHistoryValues {
        param($AdObject)
        $raw = Get-PropValue -InputObject $AdObject -Name 'sIDHistory'
        if ($null -eq $raw) { return @() }
        return @(foreach ($item in $raw) { $s = ConvertTo-SidString $item; if ($s) { $s } })
    }

    # RFC 4515 escaping for values placed in LDAP filters (backslash first).
    function ConvertTo-LdapFilterValue {
        param([Parameter(Mandatory)][string]$Value)
        return $Value.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
    }

    # Prevent CSV/formula injection when files are opened in Excel.
    function ConvertTo-SafeCsvValue {
        param($Value)
        if ($null -eq $Value) { return '' }
        $s = [string]$Value
        if ($s -match '^[=+\-@\t\r]') { return "'" + $s }
        return $s
    }

    function Export-SafeCsv {
        param([Parameter(Mandatory)][object[]]$Rows, [Parameter(Mandatory)][string]$Path)
        $Rows | ForEach-Object {
            $row = [ordered]@{}
            foreach ($p in $_.PSObject.Properties) { $row[$p.Name] = ConvertTo-SafeCsvValue $p.Value }
            [pscustomobject]$row
        } | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
    }

    function Resolve-Account {
        param([Parameter(Mandatory)][string]$Value, [Parameter(Mandatory)][hashtable]$AdParams)
        if ($Value -match $GuidPattern) {
            $g = $Value.Trim('{', '}')     # validated hex GUID, safe to embed
            $found = @(Get-ADObject -Filter "ObjectGUID -eq '$g'" -Properties $Properties @AdParams)
        }
        else {
            $filter = '(sAMAccountName={0})' -f (ConvertTo-LdapFilterValue $Value)
            $found = @(Get-ADObject -LDAPFilter $filter -Properties $Properties @AdParams)
        }
        if ($found.Count -gt 1) { throw "Identity '$Value' matched more than one object." }
        if ($found.Count -eq 1) { return $found[0] }
        return $null
    }

    # Returns @(Risk, Category, SourceDomain).
    function Get-SidRisk {
        param([Parameter(Mandatory)][string]$Sid)
        if ($Sid -notmatch $SidPattern) { return @('High', 'Unparseable', '') }
        $rid = [long]($Sid.Split('-')[-1])

        if ($Sid -like 'S-1-5-32-*') {
            if ($PrivilegedBuiltinRids -contains $rid) { return @('Critical', 'PrivilegedBuiltin', 'BUILTIN') }
            return @('High', 'Builtin', 'BUILTIN')
        }
        if ($Sid -notmatch $DomainSidRegex) { return @('High', 'WellKnown', '') }
        $domSid = $Matches[1]

        $source = $domSid
        if ($ForestDomainSids.ContainsKey($domSid)) { $source = $ForestDomainSids[$domSid] }
        elseif ($TrustedDomainSids.ContainsKey($domSid)) { $source = $TrustedDomainSids[$domSid] }

        if ($domSid -eq $OwnDomainSid)                  { return @('Critical', 'SameDomain', $source) }
        if ($PrivilegedDomainRids -contains $rid)       { return @('Critical', 'PrivilegedRid', $source) }
        if ($ForestDomainSids.ContainsKey($domSid))     { return @('Medium', 'IntraForest', $source) }
        if ($TrustedDomainSids.ContainsKey($domSid))    { return @('Medium', 'TrustedDomain', $source) }
        return @('Low', 'Orphaned', $source)
    }

    # Prompts until at least one valid username is entered (max 3 attempts).
    function Read-Usernames {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $raw = Read-Host 'Enter username(s) to remediate (comma-separated)'
            if ([string]::IsNullOrWhiteSpace($raw)) { Write-Warning 'No username entered.'; continue }
            if ($raw.Length -gt 10000) { Write-Warning 'Input too long.'; continue }

            $names = @($raw.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
            $invalid = @($names | Where-Object { $_ -notmatch $IdentityPattern })
            if ($invalid.Count -gt 0) {
                Write-Warning ('Invalid username(s): {0}. Usernames cannot contain " / \ [ ] : ; | = , + * ? < > @' -f ($invalid -join ', '))
                continue
            }
            if ($names.Count -gt 0) { return $names }
        }
        throw 'No valid username entered after 3 attempts.'
    }
    #endregion
}

process {
    foreach ($i in @($Identity)) {
        if ($null -eq $i) { continue }
        $v = $i.Trim()
        if ($v -and ($inputIds -notcontains $v)) { $inputIds += $v }
    }
}

end {
    try {
        $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $outDir = (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath

        if (@($inputIds).Count -eq 0) { $inputIds = @(Read-Usernames) }

        # Connection: pin every read and write to one DC so verification is consistent.
        $credParams = @{}
        if ($PSBoundParameters.ContainsKey('Credential') -and $null -ne $Credential) { $credParams['Credential'] = $Credential }
        $adParams = @{} + $credParams
        if ($Server) { $adParams['Server'] = $Server }

        $domain = Get-ADDomain @adParams
        $OwnDomainSid = [string]$domain.DomainSID
        if (-not $adParams.ContainsKey('Server')) { $adParams['Server'] = [string]$domain.PDCEmulator }
        Write-Verbose "Using $($adParams['Server']) in $($domain.DNSRoot)."

        # SID-to-domain maps (used only for risk labels; failures are non-fatal).
        $ForestDomainSids = @{}
        foreach ($d in @((Get-ADForest @adParams).Domains)) {
            try {
                $dd = Get-ADDomain -Identity $d -Server $d @credParams
                $ForestDomainSids[[string]$dd.DomainSID] = [string]$dd.DNSRoot
            }
            catch { Write-Warning "Could not query forest domain '$d': $($_.Exception.Message)" }
        }

        $TrustedDomainSids = @{}
        try {
            $trusts = @(Get-ADObject -LDAPFilter '(objectClass=trustedDomain)' -SearchBase $domain.SystemsContainer `
                        -SearchScope OneLevel -Properties securityIdentifier, trustPartner @adParams)
            foreach ($t in $trusts) {
                $sidStr = ConvertTo-SidString (Get-PropValue -InputObject $t -Name 'securityIdentifier')
                if ($sidStr) { $TrustedDomainSids[$sidStr] = [string]$t.trustPartner }
            }
        }
        catch { Write-Warning "Could not read trusts (labels may show 'Low' instead of 'Medium'): $($_.Exception.Message)" }

        # Resolve accounts and collect findings.
        $notFound = 0
        $findings = @(
            foreach ($id in @($inputIds)) {
                $o = Resolve-Account -Value $id -AdParams $adParams
                if ($null -eq $o) { Write-Warning "Account '$id' not found."; $notFound++; continue }

                $sids = @(Get-SidHistoryValues $o)
                if ($sids.Count -eq 0) { Write-Host "$id : no sIDHistory, nothing to do."; continue }

                foreach ($sid in $sids) {
                    $risk = @(Get-SidRisk -Sid $sid)
                    [pscustomobject]@{
                        Input             = $id
                        SamAccountName    = [string](Get-PropValue -InputObject $o -Name 'sAMAccountName')
                        DistinguishedName = [string]$o.DistinguishedName
                        ObjectGUID        = [string]$o.ObjectGUID
                        ObjectSid         = ConvertTo-SidString (Get-PropValue -InputObject $o -Name 'objectSid')
                        SidHistoryValue   = $sid
                        Risk              = $risk[0]
                        Category          = $risk[1]
                        SourceDomain      = $risk[2]
                    }
                }
            }
        )

        if ($findings.Count -eq 0) {
            Write-Host 'No sIDHistory found on the accounts entered.'
            if ($notFound -gt 0) { exit 1 }
            exit 0
        }

        if (@($findings | Where-Object { $_.Risk -eq 'Critical' }).Count -gt 0) {
            Write-Warning 'Critical values found (possible SID-History injection). Keep the backup CSV and review DC Security events 4738/4742/4765/4766.'
        }

        # Backup must succeed before any change is made.
        $backupPath = Join-Path $outDir "SIDHistory_PreChangeBackup_$timestamp.csv"
        Export-SafeCsv -Rows $findings -Path $backupPath
        if (-not (Test-Path -LiteralPath $backupPath)) { throw 'Pre-change backup was not written; aborting.' }
        Write-Host "Pre-change backup: $backupPath"

        $failures = 0
        $executedBy = "$env:USERDOMAIN\$env:USERNAME"

        $results = @(
            foreach ($group in @($findings | Group-Object -Property ObjectGUID)) {
                $members = @($group.Group)
                $first = $members[0]
                $sids = [string[]]@($members | ForEach-Object { $_.SidHistoryValue })
                $status = @{}

                if ($PSCmdlet.ShouldProcess($first.SamAccountName, "Remove $($sids.Count) sIDHistory value(s): $($sids -join ', ')")) {
                    try {
                        Set-ADObject -Identity $first.ObjectGUID -Remove @{ sIDHistory = $sids } @adParams
                        $remaining = @(Get-SidHistoryValues (Get-ADObject -Identity $first.ObjectGUID -Properties sIDHistory @adParams))
                        foreach ($s in $sids) {
                            if ($remaining -contains $s) { $status[$s] = @('Failed', 'Value still present after removal.'); $failures++ }
                            else { $status[$s] = @('Removed', '') }
                        }
                    }
                    catch {
                        $msg = $_.Exception.Message
                        foreach ($s in $sids) { $status[$s] = @('Error', $msg) }
                        $failures++
                        Write-Warning "Failed on '$($first.SamAccountName)': $msg"
                    }
                }
                else {
                    foreach ($s in $sids) { $status[$s] = @('Skipped', 'WhatIf or declined at confirmation.') }
                }

                foreach ($f in $members) {
                    [pscustomobject]@{
                        Timestamp         = (Get-Date -Format 'o')
                        SamAccountName    = $f.SamAccountName
                        DistinguishedName = $f.DistinguishedName
                        SidHistoryValue   = $f.SidHistoryValue
                        Risk              = $f.Risk
                        Category          = $f.Category
                        Status            = $status[$f.SidHistoryValue][0]
                        Detail            = $status[$f.SidHistoryValue][1]
                        DomainController  = $adParams['Server']
                        ExecutedBy        = $executedBy
                    }
                }
            }
        )

        $resultsPath = Join-Path $outDir "SIDHistory_Results_$timestamp.csv"
        Export-SafeCsv -Rows $results -Path $resultsPath
        Write-Host "Results: $resultsPath"
        $results | Format-Table SamAccountName, SidHistoryValue, Risk, Status -AutoSize | Out-Host

        if ($failures -gt 0 -or $notFound -gt 0) { exit 1 }
        exit 0
    }
    catch {
        # -ErrorAction Continue so the message prints instead of re-throwing under 'Stop'.
        $line = $_.InvocationInfo.ScriptLineNumber
        Write-Error -Message "SID history script failed at line ${line}: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
