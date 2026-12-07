#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Reports whether the Active Directory accounts behind a list of email addresses are enabled or disabled.

.DESCRIPTION
    READ-ONLY. This script makes no changes to Active Directory.

    Reads email addresses from a .txt file (one per line) or a .csv file, looks each one up in AD by
    mail, userPrincipalName, and proxyAddresses (smtp:), and exports a CSV report with one row per
    unique email address.

    Security and performance:
      - Every input value is normalized (whitespace, non-breaking spaces, and "mailto:" removed),
        checked against an email format pattern, and LDAP-escaped per RFC 4515 before it is used
        in a filter, which prevents LDAP filter injection.
      - Lookups are batched (default 50 addresses per LDAP query) instead of one query per user.
      - Values written to the report are neutralized against CSV/formula injection when opened in Excel.
      - If a batch fails, those rows are marked LookupError and the script continues with the rest.

    Status values in the report:
      Enabled          One matching account, enabled
      Disabled         One matching account, disabled
      NotFound         No user account has this address
      MultipleMatches  More than one account has this address (review manually)
      InvalidFormat    Value is not a valid email address (not looked up)
      LookupError      The AD query for this batch failed (see Note column)

.PARAMETER InputPath
    Path to a .txt file (one email per line) or a .csv file.

.PARAMETER EmailColumn
    Column header that holds the email addresses when InputPath is a .csv. Default: Email

.PARAMETER OutputPath
    Path for the CSV report. Default: ADUserStatus_<timestamp>.csv in the same folder as InputPath.
    The script will not overwrite an existing file.

.PARAMETER Server
    Domain controller or domain to query. Default: the computer's domain.

.PARAMETER SearchBase
    Distinguished name of an OU to limit the search to. Default: the whole domain.

.PARAMETER Credential
    Alternate credential for the AD queries. Read access is sufficient.

.PARAMETER BatchSize
    Number of addresses per LDAP query (1-200). Default: 50

.PARAMETER PassThru
    Also write the result objects to the pipeline.

.EXAMPLE
    .\Get-ADUserStatusByEmail.ps1 -InputPath .\users.txt

.EXAMPLE
    .\Get-ADUserStatusByEmail.ps1 -InputPath .\export.csv -EmailColumn 'Email Address' -Server dc01.corp.example.com

.NOTES
    Requirements: RSAT Active Directory module and read access to AD.
    LastLogonDate comes from lastLogonTimestamp, which replicates on a roughly 9-14 day schedule.
    Use it as an approximate value only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) { throw "File not found: $_" }
        if ([System.IO.Path]::GetExtension($_) -notin '.txt', '.csv') { throw 'InputPath must be a .txt or .csv file.' }
        $true
    })]
    [string]$InputPath,

    [ValidateNotNullOrEmpty()]
    [string]$EmailColumn = 'Email',

    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [ValidatePattern('^[A-Za-z0-9.\-]+(:\d{1,5})?$')]
    [string]$Server,

    [ValidateNotNullOrEmpty()]
    [string]$SearchBase,

    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential = [System.Management.Automation.PSCredential]::Empty,

    [ValidateRange(1, 200)]
    [int]$BatchSize = 50,

    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Helper functions

function Get-NormalizedEmail {
    # Removes whitespace, non-breaking/zero-width spaces, BOMs, and a "mailto:" prefix; lowercases the result.
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    $s = ([string]$Value) -replace '[ ​‌‍﻿]', ''
    $s = $s.Trim() -replace '^(?i)mailto:', ''
    return $s.ToLowerInvariant()
}

function ConvertTo-LdapFilterValue {
    # RFC 4515 escaping: * ( ) \ NUL must be escaped as \xx. Control characters and
    # non-ASCII bytes are escaped as well so the filter is plain ASCII.
    param([Parameter(Mandatory)][string]$Value)
    $sb = [System.Text.StringBuilder]::new()
    foreach ($b in [System.Text.Encoding]::UTF8.GetBytes($Value)) {
        if ($b -lt 0x20 -or $b -ge 0x7F -or $b -eq 0x28 -or $b -eq 0x29 -or $b -eq 0x2A -or $b -eq 0x5C) {
            [void]$sb.AppendFormat('\{0:x2}', $b)
        }
        else {
            [void]$sb.Append([char]$b)
        }
    }
    return $sb.ToString()
}

function ConvertTo-SafeCsvValue {
    # Prevents CSV/formula injection when the report is opened in Excel.
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    $s = [string]$Value
    if ($s -match '^[=+\-@\t\r]') { return "'" + $s }
    return $s
}

function Get-ADProp {
    # Safe property read under StrictMode (returns $null when the attribute is not set).
    param([Parameter(Mandatory)][object]$Object, [Parameter(Mandatory)][string]$Name)
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function New-ResultRow {
    param(
        [Parameter(Mandatory)][string]$Email,
        [Parameter(Mandatory)][string]$Status,
        [object[]]$Users = @(),
        [string]$Note = ''
    )
    $join = { param($prop) (@($Users | ForEach-Object { Get-ADProp -Object $_ -Name $prop }) | Where-Object { $null -ne $_ }) -join '; ' }

    [pscustomobject]@{
        Email                 = ConvertTo-SafeCsvValue $Email
        Status                = $Status
        SamAccountName        = ConvertTo-SafeCsvValue (& $join 'SamAccountName')
        DisplayName           = ConvertTo-SafeCsvValue (& $join 'displayName')
        Enabled               = (& $join 'Enabled')
        LockedOut             = (& $join 'LockedOut')
        AccountExpirationDate = (& $join 'AccountExpirationDate')
        LastLogonDate         = (& $join 'LastLogonDate')
        DistinguishedName     = ConvertTo-SafeCsvValue (& $join 'DistinguishedName')
        Note                  = ConvertTo-SafeCsvValue $Note
    }
}

#endregion

# Practical email pattern (local part per RFC 5322 atext plus dots; domain made of DNS labels).
$EmailPattern = '^[a-z0-9.!#$%&''*+/=?^_`{|}~-]{1,64}@[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$'

#region Output path

if (-not $OutputPath) {
    $folder = Split-Path -Path (Resolve-Path -LiteralPath $InputPath).ProviderPath -Parent
    $OutputPath = Join-Path $folder ('ADUserStatus_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))
}
if ([System.IO.Path]::GetExtension($OutputPath) -ne '.csv') {
    throw 'OutputPath must end in .csv'
}
$outDir = Split-Path -Path $OutputPath -Parent
if ($outDir -and -not (Test-Path -LiteralPath $outDir -PathType Container)) {
    throw "Output folder does not exist: $outDir"
}
if (Test-Path -LiteralPath $OutputPath) {
    throw "Output file already exists and will not be overwritten: $OutputPath"
}

#endregion

#region Read and validate input

try {
    if ([System.IO.Path]::GetExtension($InputPath) -eq '.csv') {
        $rows = @(Import-Csv -LiteralPath $InputPath)
        if ($rows.Count -eq 0) { throw 'The CSV file has no data rows.' }
        $headers = @($rows[0].PSObject.Properties.Name)
        if ($EmailColumn -notin $headers) {
            throw "Column '$EmailColumn' not found. Columns in file: $($headers -join ', ')"
        }
        $rawValues = @($rows | ForEach-Object { $_.$EmailColumn })
    }
    else {
        $rawValues = @(Get-Content -LiteralPath $InputPath)
    }
}
catch {
    throw "Failed to read input file '$InputPath': $($_.Exception.Message)"
}

$ordered   = [System.Collections.Generic.List[string]]::new()   # unique emails, input order
$seen      = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$toLookup  = [System.Collections.Generic.List[string]]::new()
$resultMap = @{}   # PowerShell hashtables are case-insensitive for string keys
$duplicateCount = 0

foreach ($raw in $rawValues) {
    $email = Get-NormalizedEmail $raw
    if ([string]::IsNullOrEmpty($email)) { continue }
    if (-not $seen.Add($email)) { $duplicateCount++; continue }

    $ordered.Add($email)
    if ($email.Length -gt 254 -or $email -notmatch $EmailPattern) {
        $resultMap[$email] = New-ResultRow -Email $email -Status 'InvalidFormat' -Note 'Not a valid email address; not looked up.'
    }
    else {
        $toLookup.Add($email)
    }
}

if ($ordered.Count -eq 0) { throw 'No email addresses found in the input file.' }
Write-Verbose ("{0} unique addresses ({1} duplicates skipped), {2} to look up." -f $ordered.Count, $duplicateCount, $toLookup.Count)

#endregion

#region Query Active Directory

$adParams = @{}
if ($Server) { $adParams['Server'] = $Server }
if ($Credential -ne [System.Management.Automation.PSCredential]::Empty) { $adParams['Credential'] = $Credential }

try {
    $domain = Get-ADDomain @adParams
    Write-Verbose "Connected to domain $($domain.DNSRoot)"
}
catch {
    throw "Unable to contact Active Directory: $($_.Exception.Message)"
}

$userParams = $adParams.Clone()
if ($SearchBase) { $userParams['SearchBase'] = $SearchBase }
$properties = @('mail', 'proxyAddresses', 'userPrincipalName', 'displayName', 'LastLogonDate', 'AccountExpirationDate', 'LockedOut')

for ($i = 0; $i -lt $toLookup.Count; $i += $BatchSize) {
    $count = [Math]::Min($BatchSize, $toLookup.Count - $i)
    $batch = $toLookup.GetRange($i, $count)
    Write-Progress -Activity 'Looking up accounts in Active Directory' `
        -Status ("{0} of {1}" -f ($i + $count), $toLookup.Count) `
        -PercentComplete ((($i + $count) / $toLookup.Count) * 100)

    $clauses = foreach ($e in $batch) {
        $v = ConvertTo-LdapFilterValue -Value $e
        "(mail=$v)(userPrincipalName=$v)(proxyAddresses=smtp:$v)"
    }
    $filter = '(&(objectCategory=person)(objectClass=user)(|{0}))' -f ($clauses -join '')

    try {
        $found = @(Get-ADUser -LDAPFilter $filter -Properties $properties @userParams)
    }
    catch {
        $msg = "AD query failed: $($_.Exception.Message)"
        Write-Warning "Batch starting at item $($i + 1): $msg"
        foreach ($e in $batch) { $resultMap[$e] = New-ResultRow -Email $e -Status 'LookupError' -Note $msg }
        continue
    }

    # Index each returned user by every address it owns (mail, UPN, smtp proxy addresses).
    $byAddress = @{}
    foreach ($u in $found) {
        $addresses = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($name in 'mail', 'userPrincipalName') {
            $val = Get-ADProp -Object $u -Name $name
            if ($val) { [void]$addresses.Add([string]$val) }
        }
        foreach ($p in @(Get-ADProp -Object $u -Name 'proxyAddresses')) {
            if ($p -and ([string]$p) -match '^(?i)smtp:(.+)$') { [void]$addresses.Add($Matches[1]) }
        }
        foreach ($a in $addresses) {
            if (-not $byAddress.ContainsKey($a)) { $byAddress[$a] = [System.Collections.Generic.List[object]]::new() }
            $byAddress[$a].Add($u)
        }
    }

    foreach ($e in $batch) {
        # Wrap in @() so a single match is still an array (StrictMode-safe .Count).
        $matched = @(if ($byAddress.ContainsKey($e)) { $byAddress[$e] })

        switch ($matched.Count) {
            0 {
                $resultMap[$e] = New-ResultRow -Email $e -Status 'NotFound'
            }
            1 {
                $u = $matched[0]
                $status = if ((Get-ADProp -Object $u -Name 'Enabled') -eq $true) { 'Enabled' } else { 'Disabled' }
                $notes = @()
                $expires = Get-ADProp -Object $u -Name 'AccountExpirationDate'
                if ($status -eq 'Enabled' -and $expires -and $expires -lt (Get-Date)) { $notes += 'Enabled but account is expired' }
                if ((Get-ADProp -Object $u -Name 'LockedOut') -eq $true) { $notes += 'Locked out' }
                $resultMap[$e] = New-ResultRow -Email $e -Status $status -Users $matched -Note ($notes -join '; ')
            }
            default {
                $resultMap[$e] = New-ResultRow -Email $e -Status 'MultipleMatches' -Users $matched `
                    -Note "$($matched.Count) accounts share this address; review manually."
            }
        }
    }
}
Write-Progress -Activity 'Looking up accounts in Active Directory' -Completed

#endregion

#region Report

$report = foreach ($e in $ordered) { $resultMap[$e] }

try {
    $report | Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8
}
catch {
    throw "Failed to write report '$OutputPath': $($_.Exception.Message)"
}

Write-Host ''
Write-Host 'Summary' -ForegroundColor Cyan
$report | Group-Object -Property Status | Sort-Object -Property Name |
    ForEach-Object { Write-Host ('  {0,-16} {1}' -f $_.Name, $_.Count) }
if ($duplicateCount -gt 0) { Write-Host ('  {0,-16} {1}' -f 'Duplicates skipped', $duplicateCount) }
Write-Host ''
Write-Host "Report saved to: $OutputPath" -ForegroundColor Green

if ($PassThru) { $report }

#endregion
