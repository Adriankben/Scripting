#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Removes sIDHistory from the Active Directory accounts you specify, after
    checking whether the old SIDs are still in use.

.DESCRIPTION
    Only the accounts you enter are touched. If -Identity is not supplied, the
    script prompts for username(s). For each account the script:
      1. Reads its sIDHistory and labels each value by risk.
      2. Optionally checks whether migration-leftover SIDs (Medium/Low) are still
         in use (see "Minimizing risk before removal" below).
      3. Writes a pre-change backup CSV (the run aborts if this fails).
      4. Removes the values that are safe to remove, re-reads the account from the
         same domain controller to verify, and writes a results CSV.
    Supports -WhatIf and -Confirm (ConfirmImpact = High).

    Written for locked-down corporate endpoints: Windows PowerShell 5.1,
    Set-StrictMode, and no direct .NET constructor or static method calls
    (keeps it compatible with Constrained Language Mode under AppLocker/WDAC).
    If your execution policy is AllSigned, sign the script before use.

    Risk labels:
      Critical  SID from the account's own domain, a privileged RID (500, 512, 519...)
                or a privileged BUILTIN group. Possible SID-History injection
                (MITRE ATT&CK T1134.005). Removed regardless of usage checks;
                keep the backup CSV as evidence.
      High      Well-known/BUILTIN SID or a value that is not a valid SID.
                Not produced by migration; removed regardless of usage checks.
      Medium    SID from another domain in this forest or a trusted domain.
      Low       SID from a domain that no longer exists or is not trusted.

    Minimizing risk before removal (Medium/Low values):
      * Check for active usage.
          -AclScanPath   Scans folder security descriptors (SDDL) on file servers
                         for the old SIDs. SDDL is read directly because normal
                         ACL views translate a sIDHistory SID to the current
                         account name and hide it.
          -UsageServer   Searches Security event 4627 (Group membership
                         information) on the servers you list for logon tokens
                         that still carry the old SIDs. Requires the "Audit Group
                         Membership" subcategory to be enabled on those servers.
                         Events 4624 and 4663 are not used: they record the
                         account's current SID only, never sIDHistory values.
        Any Medium/Low SID found in use is NOT removed unless -Force is used.
      * Re-ACL legacy resources. Use the AclReferences CSV this script writes as
        the work list for your permission translation tool (for example ADMT
        Security Translation or SetACL) to replace the old SIDs with the accounts'
        current SIDs on file shares, Exchange and servers, then re-run this script.
      Share-level permissions, Exchange, SQL and application-level ACLs are not
      scanned; check those separately.

    WARNING: Removal cannot be undone with normal tools. Re-adding values needs
    migration tooling (DsAddSidHistory) or an authoritative restore.

.PARAMETER Identity
    One or more accounts, by sAMAccountName (computers end in $) or objectGUID.
    Accepts pipeline input. If omitted, the script prompts for username(s).

.PARAMETER AclScanPath
    Folder paths (local or UNC, e.g. \\fs01\Finance) to scan for old SIDs.

.PARAMETER AclScanDepth
    Folder levels below each AclScanPath to scan (0-10). Default 2.

.PARAMETER AclScanMaxItems
    Maximum folders scanned per path. Default 5000.

.PARAMETER UsageServer
    Servers whose Security log is searched for event 4627 carrying the old SIDs.

.PARAMETER UsageDays
    How many days back to search the Security log (1-90). Default 30.

.PARAMETER UsageMaxEvents
    Maximum 4627 events read per server. Default 20000.

.PARAMETER Force
    Remove Medium/Low values even when the usage checks find them in use.

.PARAMETER Server
    Domain controller to use. Defaults to the PDC emulator.

.PARAMETER Credential
    Optional alternate credential (used for AD and remote event log queries).

.PARAMETER OutputDirectory
    Existing folder for the CSV files. Defaults to the current folder.

.EXAMPLE
    .\Remove-AccountSIDHistory.ps1
    Prompts for username(s), then removes their sIDHistory (with confirmation).

.EXAMPLE
    .\Remove-AccountSIDHistory.ps1 -Identity jsmith -AclScanPath \\fs01\Finance, \\fs02\Eng -UsageServer fs01, fs02 -WhatIf
    Check whether jsmith's old SIDs are still referenced or used, without changing anything.

.EXAMPLE
    Get-Content .\accounts.txt | .\Remove-AccountSIDHistory.ps1 -AclScanPath \\fs01\Shares -UsageServer fs01 -Confirm:$false
    Process every account in a text file; values still in use are skipped.

.NOTES
    Requires the RSAT Active Directory module and write access to the sIDHistory
    attribute on the target accounts. -AclScanPath needs read-permissions access to
    the folders; -UsageServer needs Event Log Readers (or equivalent) on each server
    and the Remote Event Log Management firewall rules enabled.
    Exit codes: 0 = success
                1 = fatal error, account not found, or a removal failed
                2 = completed, but one or more values were kept because they are in use
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [Alias('SamAccountName')]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[^"/\\\[\]:;|=,+*?<>@\x00-\x1F]{1,256}$')]
    [string[]]$Identity,

    [ValidateCount(1, 50)]
    [ValidateScript({
        if ($_ -match '[\x00-\x1F]') { throw 'AclScanPath contains control characters.' }
        if (-not (Test-Path -LiteralPath $_ -PathType Container)) { throw "AclScanPath '$_' does not exist or is not a folder." }
        $true
    })]
    [string[]]$AclScanPath,

    [ValidateRange(0, 10)]
    [int]$AclScanDepth = 2,

    [ValidateRange(1, 1000000)]
    [int]$AclScanMaxItems = 5000,

    [ValidateCount(1, 50)]
    [ValidatePattern('^[A-Za-z0-9](?:[A-Za-z0-9\-\.]{0,252})$')]
    [string[]]$UsageServer,

    [ValidateRange(1, 90)]
    [int]$UsageDays = 30,

    [ValidateRange(1, 1000000)]
    [int]$UsageMaxEvents = 20000,

    [switch]$Force,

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
    $GatedRisks = @('Medium', 'Low')   # migration leftovers: subject to usage checks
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

    # Builds one regex that matches any of the given SIDs as a whole SID.
    # Inputs are pre-validated against $SidPattern (digits, 'S' and '-' only), so no escaping is needed.
    function New-SidRegex {
        param([Parameter(Mandatory)][string[]]$Sids)
        return '(?:' + ($Sids -join '|') + ')(?!\d)'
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

    # Scans folder security descriptors (owner, group, DACL, SACL via SDDL) for the SIDs.
    function Find-SidInAcl {
        param(
            [Parameter(Mandatory)][string[]]$Paths,
            [Parameter(Mandatory)][string[]]$Sids,
            [Parameter(Mandatory)][int]$Depth,
            [Parameter(Mandatory)][int]$MaxItems
        )
        $sidRegex = New-SidRegex -Sids $Sids
        foreach ($root in $Paths) {
            Write-Host "Scanning permissions under $root (depth $Depth, max $MaxItems folders)..."
            $scanned = 0
            $denied = 0
            $childLimit = $MaxItems - 1          # the root folder counts as one item
            $children = @()
            if ($childLimit -gt 0) {
                $children = @(Get-ChildItem -LiteralPath $root -Directory -Recurse -Depth $Depth -Force -ErrorAction SilentlyContinue -ErrorVariable listErrors |
                              Select-Object -First $childLimit)
            }
            else { $listErrors = @() }
            $folders = @(Get-Item -LiteralPath $root -Force) + $children
            $denied += @($listErrors).Count

            foreach ($f in $folders) {
                $scanned++
                $sddl = $null
                try { $sddl = (Get-Acl -LiteralPath $f.FullName).Sddl }
                catch { $denied++; continue }
                if (-not $sddl -or $sddl -notmatch $sidRegex) { continue }
                foreach ($sid in $Sids) {
                    if ($sddl -match ($sid + '(?!\d)')) {
                        [pscustomobject]@{ SidHistoryValue = $sid; Path = $f.FullName }
                    }
                }
            }
            if ($scanned -ge $MaxItems) { Write-Warning "$root : stopped at -AclScanMaxItems ($MaxItems); results may be incomplete." }
            if ($denied -gt 0) { Write-Warning "$root : $denied folder(s) could not be read; results may be incomplete." }
        }
    }

    # Searches event 4627 (Group membership information) for logon tokens carrying the SIDs.
    function Find-SidInTokenEvents {
        param(
            [Parameter(Mandatory)][string[]]$Servers,
            [Parameter(Mandatory)][string[]]$Sids,
            [Parameter(Mandatory)][int]$Days,
            [Parameter(Mandatory)][int]$MaxEvents,
            [hashtable]$CredParams = @{}
        )
        $sidRegex = New-SidRegex -Sids $Sids
        $start = (Get-Date).AddDays(-$Days)
        foreach ($srv in $Servers) {
            Write-Host "Searching event 4627 on $srv (last $Days days, max $MaxEvents events)..."
            $events = @()
            try {
                $events = @(Get-WinEvent -ComputerName $srv -FilterHashtable @{ LogName = 'Security'; Id = 4627; StartTime = $start } `
                            -MaxEvents $MaxEvents @CredParams -ErrorAction Stop)
            }
            catch {
                if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                    Write-Warning "$srv : no 4627 events in range. Confirm 'Audit Group Membership' is enabled, or this check proves nothing."
                }
                else {
                    Write-Warning "$srv : event log query failed: $($_.Exception.Message)"
                }
                continue
            }
            if ($events.Count -ge $MaxEvents) { Write-Warning "$srv : reached -UsageMaxEvents ($MaxEvents); older events were not checked." }

            $hits = @{}
            foreach ($e in $events) {
                $props = @($e.Properties)
                if ($props.Count -lt 12) { continue }
                $groups = [string]$props[11].Value      # GroupMembership field
                if ($groups -notmatch $sidRegex) { continue }
                foreach ($sid in $Sids) {
                    if ($groups -match ($sid + '(?!\d)')) {
                        $key = $sid
                        if (-not $hits.ContainsKey($key)) {
                            $hits[$key] = @{ Logons = 0; LastSeen = $e.TimeCreated; Account = '' }
                        }
                        $hits[$key].Logons++
                        if ($e.TimeCreated -ge $hits[$key].LastSeen) {
                            $hits[$key].LastSeen = $e.TimeCreated
                            $hits[$key].Account = '{0}\{1}' -f [string]$props[6].Value, [string]$props[5].Value
                        }
                    }
                }
            }
            foreach ($k in $hits.Keys) {
                [pscustomobject]@{
                    SidHistoryValue = $k
                    Server          = $srv
                    LogonCount      = $hits[$k].Logons
                    LastSeen        = $hits[$k].LastSeen
                    LastAccount     = $hits[$k].Account
                }
            }
        }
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
                        AclReferences     = 'Not checked'
                        TokenUsage        = 'Not checked'
                        InUse             = $false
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

        #region Usage checks (read-only; run even with -WhatIf)
        $gatedSids = @($findings | Where-Object { $GatedRisks -contains $_.Risk -and $_.SidHistoryValue -match $SidPattern } |
                       ForEach-Object { $_.SidHistoryValue } | Select-Object -Unique)

        if ($gatedSids.Count -gt 0) {
            if ($AclScanPath) {
                $aclHits = @(Find-SidInAcl -Paths $AclScanPath -Sids $gatedSids -Depth $AclScanDepth -MaxItems $AclScanMaxItems)
                if ($aclHits.Count -gt 0) {
                    $aclPath = Join-Path $outDir "SIDHistory_AclReferences_$timestamp.csv"
                    Export-SafeCsv -Rows $aclHits -Path $aclPath
                    Write-Host "Folders still referencing old SIDs (re-ACL work list): $aclPath"
                }
                foreach ($f in $findings) {
                    if ($gatedSids -notcontains $f.SidHistoryValue) { continue }
                    $n = @($aclHits | Where-Object { $_.SidHistoryValue -eq $f.SidHistoryValue }).Count
                    $f.AclReferences = if ($n -gt 0) { "$n folder(s)" } else { 'None found' }
                    if ($n -gt 0) { $f.InUse = $true }
                }
            }

            if ($UsageServer) {
                $tokenHits = @(Find-SidInTokenEvents -Servers $UsageServer -Sids $gatedSids -Days $UsageDays -MaxEvents $UsageMaxEvents -CredParams $credParams)
                if ($tokenHits.Count -gt 0) {
                    $usagePath = Join-Path $outDir "SIDHistory_TokenUsage_$timestamp.csv"
                    Export-SafeCsv -Rows $tokenHits -Path $usagePath
                    Write-Host "Logons still carrying old SIDs: $usagePath"
                }
                foreach ($f in $findings) {
                    if ($gatedSids -notcontains $f.SidHistoryValue) { continue }
                    $hit = @($tokenHits | Where-Object { $_.SidHistoryValue -eq $f.SidHistoryValue })
                    if ($hit.Count -gt 0) {
                        $total = ($hit | Measure-Object -Property LogonCount -Sum).Sum
                        $f.TokenUsage = "$total logon(s) on $(@($hit | ForEach-Object { $_.Server }) -join ', ')"
                        $f.InUse = $true
                    }
                    else { $f.TokenUsage = 'None found' }
                }
            }

            if (-not $AclScanPath -and -not $UsageServer) {
                Write-Warning ('{0} migration-leftover SID(s) were not checked for active use. Consider -AclScanPath and -UsageServer before removing them.' -f $gatedSids.Count)
            }
        }
        #endregion

        # Backup must succeed before any change is made.
        $backupPath = Join-Path $outDir "SIDHistory_PreChangeBackup_$timestamp.csv"
        Export-SafeCsv -Rows $findings -Path $backupPath
        if (-not (Test-Path -LiteralPath $backupPath)) { throw 'Pre-change backup was not written; aborting.' }
        Write-Host "Pre-change backup: $backupPath"

        $failures = 0
        $kept = 0
        $executedBy = "$env:USERDOMAIN\$env:USERNAME"

        $results = @(
            foreach ($group in @($findings | Group-Object -Property ObjectGUID)) {
                $members = @($group.Group)
                $first = $members[0]
                $status = @{}

                # Values in use are kept unless -Force; Critical/High are never gated.
                $blocked = @($members | Where-Object { $_.InUse -and -not $Force })
                foreach ($b in $blocked) {
                    $status[$b.SidHistoryValue] = @('Kept', 'Still in use; re-ACL resources, then re-run (or use -Force).')
                    $kept++
                }
                $sids = [string[]]@($members | Where-Object { -not ($_.InUse -and -not $Force) } | ForEach-Object { $_.SidHistoryValue })

                if ($sids.Count -gt 0) {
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
                }

                foreach ($f in $members) {
                    [pscustomobject]@{
                        Timestamp         = (Get-Date -Format 'o')
                        SamAccountName    = $f.SamAccountName
                        DistinguishedName = $f.DistinguishedName
                        SidHistoryValue   = $f.SidHistoryValue
                        Risk              = $f.Risk
                        Category          = $f.Category
                        AclReferences     = $f.AclReferences
                        TokenUsage        = $f.TokenUsage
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
        $results | Format-Table SamAccountName, SidHistoryValue, Risk, AclReferences, TokenUsage, Status -AutoSize | Out-Host

        if ($failures -gt 0 -or $notFound -gt 0) { exit 1 }
        if ($kept -gt 0) { exit 2 }
        exit 0
    }
    catch {
        # -ErrorAction Continue so the message prints instead of re-throwing under 'Stop'.
        $line = $_.InvocationInfo.ScriptLineNumber
        Write-Error -Message "SID history script failed at line ${line}: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
