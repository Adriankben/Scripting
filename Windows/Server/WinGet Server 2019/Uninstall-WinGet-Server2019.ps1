<#
.SYNOPSIS
    Reverses Install-WinGet-Server2019.ps1.

.DESCRIPTION
    Reads the rollback state file written by the install script and removes only what it added:
      - App Installer (winget) for all users, and its machine-wide provisioning
      - VCLibs / UI.Xaml dependency packages, only if they were not present before and nothing else uses them
      - The winget PATH entry
      - The VC++ redistributable, only if the install script installed it AND -RemoveVCRedist is passed
        (other software often depends on it, so it is kept by default)

    Without a state file it falls back to removing App Installer and the PATH entry only.

.PARAMETER WorkDir
    Same folder the install script used. Default C:\ProgramData\WinGetInstall.

.PARAMETER RemoveVCRedist
    Also uninstall the VC++ 2015-2022 x64 runtime if the install script added it.

.PARAMETER WhatIf
    Show what would be removed without changing anything.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Uninstall-WinGet-Server2019.ps1 -WhatIf
    powershell.exe -ExecutionPolicy Bypass -File .\Uninstall-WinGet-Server2019.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$WorkDir = "$env:ProgramData\WinGetInstall",
    [switch]$RemoveVCRedist
)

$ErrorActionPreference = 'Continue'   # keep going so one failed step doesn't block the rest
# ---------------------------------------------------------------- secure working folder
# The working folder holds the rollback state, the WindowsApps permission backup and downloaded
# installers, all of which are later used with administrator rights. It is restricted to SYSTEM and
# Administrators, owned by the Administrators group, and checked for planted links or files before use.
$AdminsSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')

function Get-TrustedOwnerSids {
    # SYSTEM, the Administrators group, the current account and direct members of local Administrators
    $sids = @('S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    try {
        $sids += @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { $_.SID.Value })
    } catch {
        # Get-LocalGroupMember fails when the group contains orphaned SIDs; the fixed list still applies
    }
    return $sids
}

function Test-IsReparsePoint([string]$Path) {
    return [bool]([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint)
}

function Get-TreeEntrySafely([string]$Path) {
    # Lists every entry under a folder without following junctions or symbolic links
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $directory = $stack.Pop()
        foreach ($entry in [IO.Directory]::GetFileSystemEntries($directory)) {
            $entry
            $attributes = [IO.File]::GetAttributes($entry)
            if (($attributes -band [IO.FileAttributes]::Directory) -and -not ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $stack.Push($entry)
            }
        }
    }
}

function Assert-NoReparsePoints([string]$Path) {
    if (Test-IsReparsePoint $Path) { throw "Refusing to delete $Path because it is a junction or symbolic link." }
    foreach ($entry in @(Get-TreeEntrySafely $Path)) {
        if (Test-IsReparsePoint $entry) { throw "Refusing to delete $Path because it contains a junction or symbolic link ($entry)." }
    }
}

function Initialize-SecureWorkDir([string]$Path) {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated (Administrator) PowerShell.'
    }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $systemFolders = @($env:SystemDrive, $env:SystemRoot, $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)}, (Split-Path $env:PUBLIC -Parent)) |
        Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    if (-not (Split-Path $full -Parent) -or $systemFolders -contains $full) {
        throw "WorkDir '$full' is a drive root or system folder. Use a dedicated folder, such as the default $env:ProgramData\WinGetInstall."
    }

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sidValue in 'S-1-5-18', 'S-1-5-32-544') {
        $sid  = New-Object System.Security.Principal.SecurityIdentifier($sidValue)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    $security.SetOwner($AdminsSid)

    if (-not (Test-Path -LiteralPath $full)) {
        [void][IO.Directory]::CreateDirectory($full, $security)
    }

    # Check the folder and everything in it before changing anything. CreateDirectory also succeeds
    # on an existing folder, so a folder someone else created first is caught here.
    $item = Get-Item -LiteralPath $full -Force
    if (-not $item.PSIsContainer -or (Test-IsReparsePoint $full)) {
        throw "$full is not a plain folder. Investigate before running again; nothing was changed."
    }
    $trusted = Get-TrustedOwnerSids
    foreach ($entry in @($full) + @(Get-TreeEntrySafely $full)) {
        if (Test-IsReparsePoint $entry) {
            throw "Junction or symbolic link found in the working folder: $entry. Investigate before running again; nothing was changed."
        }
        $owner = (Get-Acl -LiteralPath $entry).GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($trusted -notcontains $owner) {
            throw "$entry is owned by $owner, which is not SYSTEM or an administrator. Investigate before running again; nothing was changed."
        }
    }

    $item.SetAccessControl($security)
}

function Set-WorkDirOwnership([string]$Path) {
    # Gives everything in the working folder to the Administrators group, so the next run passes the
    # owner check whichever admin account or SYSTEM runs it
    try {
        foreach ($entry in @($Path) + @(Get-TreeEntrySafely $Path)) {
            if (Test-IsReparsePoint $entry) { continue }
            $fsItem = Get-Item -LiteralPath $entry -Force
            $sec = $fsItem.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Owner)
            if (-not $sec.GetOwner([Security.Principal.SecurityIdentifier]).Equals($AdminsSid)) {
                $sec.SetOwner($AdminsSid)
                $fsItem.SetAccessControl($sec)
            }
        }
    } catch {
        Write-Host ('[WARN] Could not give {0} to the Administrators group: {1}' -f $Path, $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Complete-Run([int]$Code) {
    try { Stop-Transcript | Out-Null } catch { }
    Set-WorkDirOwnership $WorkDir
    exit $Code
}

try {
    Initialize-SecureWorkDir $WorkDir
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$logFile = Join-Path $WorkDir ("uninstall-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
Start-Transcript -Path $logFile -Append | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "[OK]   $msg" -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host "[WARN] $msg" -ForegroundColor Yellow }

function Enable-Privilege($name) {
    # Setting the owner to another account (TrustedInstaller) needs SeRestorePrivilege enabled.
    # Administrators hold it but it starts disabled, and icacls doesn't enable it itself.
    # Child processes such as icacls.exe inherit the enabled privilege.
    if (-not ('WinGetTokenPriv' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinGetTokenPriv {
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct TokPriv { public int Count; public long Luid; public int Attr; }
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValue(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokPriv state, int len, IntPtr prev, IntPtr retLen);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    public static bool Enable(string name) {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out token)) return false;   // ADJUST_PRIVILEGES | QUERY
        try {
            TokPriv tp; tp.Count = 1; tp.Attr = 2;                                    // SE_PRIVILEGE_ENABLED
            if (!LookupPrivilegeValue(null, name, out tp.Luid)) return false;
            if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
            return Marshal.GetLastWin32Error() == 0;                                  // 1300 = not held
        } finally { CloseHandle(token); }
    }
}
'@
    }
    return [WinGetTokenPriv]::Enable($name)
}

function Set-OwnerTrustedInstaller($dir) {
    if (-not (Enable-Privilege 'SeRestorePrivilege')) { Write-Warn2 'Could not enable SeRestorePrivilege' }
    $out = & icacls.exe $dir /setowner 'NT SERVICE\TrustedInstaller' /t /c /q 2>&1
    $owner = try { (Get-Acl $dir).Owner } catch { '<unreadable>' }
    if ($LASTEXITCODE -ne 0 -or $owner -notmatch 'TrustedInstaller') {
        Write-Warn2 "Owner of $dir is still $owner (icacls exit $LASTEXITCODE): $out"
        return $false
    }
    return $true
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run this script from an elevated (Administrator) PowerShell.' -ForegroundColor Red
    Complete-Run 1
}

$stateFile = Join-Path $WorkDir 'rollback-state.json'
$state = $null
if (Test-Path $stateFile) {
    $state = Get-Content $stateFile -Raw | ConvertFrom-Json
    Write-Host "Using rollback state from $($state.Created)"
} else {
    Write-Warn2 "No state file at $stateFile. Removing App Installer and the PATH entry only; dependencies and VC++ are left alone."
}
$errors = 0

# ------------------------------------------------------------------ stop winget processes
Get-Process winget, WindowsPackageManagerServer -ErrorAction SilentlyContinue | ForEach-Object {
    if ($PSCmdlet.ShouldProcess($_.Name, 'Stop process')) { $_ | Stop-Process -Force }
}

# ------------------------------------------------------------------ 0. folder permissions
# The backup must be in the working folder and may only be restored onto C:\Program Files\WindowsApps
$aclBackupOk = $false
if ($state -and $state.AclBackupFile -and $state.AclBackupParent) {
    $workFull    = [IO.Path]::GetFullPath($WorkDir).TrimEnd('\') + '\'
    $appsFull    = [IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'WindowsApps')).TrimEnd('\')
    $backupFull  = [IO.Path]::GetFullPath([string]$state.AclBackupFile)
    $parentFull  = [IO.Path]::GetFullPath([string]$state.AclBackupParent).TrimEnd('\')
    if (-not $backupFull.StartsWith($workFull, [StringComparison]::OrdinalIgnoreCase) -or $parentFull -ine $appsFull) {
        Write-Warn2 "Permission backup paths in the state file are outside the expected folders; not restoring. Backup: $backupFull  Target: $parentFull"
        $errors++
    } elseif ((Test-Path -LiteralPath $backupFull) -and (Test-Path -LiteralPath $parentFull)) {
        $aclBackupOk = $true
    }
}
if ($aclBackupOk) {
    Write-Step 'Restoring original WindowsApps folder permissions'
    if ($PSCmdlet.ShouldProcess($state.AclBackupParent, 'icacls /restore')) {
        # Take ownership to rewrite the ACL, then give it back to TrustedInstaller
        $first = (Get-Content $state.AclBackupFile -Encoding Unicode -TotalCount 1).Trim()
        $dir = Join-Path $state.AclBackupParent $first
        $null = & takeown.exe /f $dir /r /a /d Y 2>&1
        $out = & icacls.exe $state.AclBackupParent /restore $state.AclBackupFile /c /q 2>&1
        if ($LASTEXITCODE -eq 0) { Write-Ok 'Permissions restored' } else { Write-Warn2 "icacls restore exit code ${LASTEXITCODE}: $out"; $errors++ }
        if (-not (Set-OwnerTrustedInstaller $dir)) { $errors++ }
    }
}

# ------------------------------------------------------------------ 1. App Installer
Write-Step 'Removing App Installer (winget)'
$wasThereBefore = $state -and (@($state.AppxBefore) | Where-Object { $_ -like 'Microsoft.DesktopAppInstaller_*' })
if ($wasThereBefore) {
    Write-Warn2 'App Installer was already installed before the install script ran; leaving it in place.'
} else {
    Get-AppxProvisionedPackage -Online | Where-Object DisplayName -eq 'Microsoft.DesktopAppInstaller' | ForEach-Object {
        if ($PSCmdlet.ShouldProcess($_.PackageName, 'Remove provisioned package')) {
            try { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction Stop | Out-Null; Write-Ok "Deprovisioned $($_.PackageName)" }
            catch { Write-Warn2 "Deprovision failed: $($_.Exception.Message)"; $errors++ }
        }
    }
    Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller | ForEach-Object {
        if ($PSCmdlet.ShouldProcess($_.PackageFullName, 'Remove package for all users')) {
            try { Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction Stop; Write-Ok "Removed $($_.PackageFullName)" }
            catch { Write-Warn2 "Remove failed: $($_.Exception.Message)"; $errors++ }
        }
    }
}

# ------------------------------------------------------------------ 2. dependencies
Write-Step 'Removing dependency packages added by the install'
if (-not $state) {
    Write-Host 'Skipped (no state file).'
} else {
    # Runtime first: it depends on VCLibs, so VCLibs can only go once the runtime is gone
    foreach ($name in 'Microsoft.WindowsAppRuntime.*','Microsoft.UI.Xaml.2.8','Microsoft.VCLibs.140.00.UWPDesktop','Microsoft.VCLibs.140.00') {
        Get-AppxPackage -AllUsers -Name $name | Where-Object { $_.Architecture -eq 'X64' -or $_.Architecture -eq 'Neutral' } | Where-Object { $_.PackageFullName -notin @($state.AppxBefore) } | ForEach-Object {
            $full = $_.PackageFullName
            # Leave it if any other installed package still depends on it
            $users = Get-AppxPackage -AllUsers | Where-Object { $_.Dependencies.PackageFullName -contains $full }
            if ($users) {
                Write-Warn2 "Keeping $full; still used by: $(($users.Name | Select-Object -Unique) -join ', ')"
            } elseif ($PSCmdlet.ShouldProcess($full, 'Remove package for all users')) {
                try { Remove-AppxPackage -Package $full -AllUsers -ErrorAction Stop; Write-Ok "Removed $full" }
                catch { Write-Warn2 "Remove failed for ${full}: $($_.Exception.Message)"; $errors++ }
            }
        }
    }
}

# ------------------------------------------------------------------ 3. PATH
Write-Step 'Removing winget from machine PATH'
$machinePath = [Environment]::GetEnvironmentVariable('Path','Machine')
$kept = $machinePath -split ';' | Where-Object { $_ -and $_ -notlike '*Microsoft.DesktopAppInstaller_*' }
$newPath = $kept -join ';'
if ($newPath -ne $machinePath.TrimEnd(';')) {
    if ($PSCmdlet.ShouldProcess('Machine PATH', 'Remove DesktopAppInstaller entries')) {
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'Machine'); Write-Ok 'PATH cleaned'
    }
} else { Write-Host 'No winget entry in PATH.' }

# ------------------------------------------------------------------ 4. VC++ redist
Write-Step 'Visual C++ redistributable'
if (-not ($state -and $state.VCRedistInstalledByUs)) {
    Write-Host 'Not installed by the install script; leaving it.'
} elseif (-not $RemoveVCRedist) {
    Write-Host 'Installed by the install script, but kept (other software often needs it). Pass -RemoveVCRedist to remove.'
} else {
    $vcExe = Join-Path $WorkDir 'downloads\vc_redist.x64.exe'
    if (-not (Test-Path $vcExe)) { Write-Warn2 "Installer not found at $vcExe; remove 'Microsoft Visual C++ 2015-2022 Redistributable (x64)' from Programs and Features."; $errors++ }
    elseif ((Get-AuthenticodeSignature -LiteralPath $vcExe).Status -ne 'Valid' -or
            (Get-AuthenticodeSignature -LiteralPath $vcExe).SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        Write-Warn2 "$vcExe is not validly signed by Microsoft; not running it."; $errors++
    }
    elseif ($PSCmdlet.ShouldProcess('VC++ 2015-2022 x64', 'Uninstall')) {
        $p = Start-Process $vcExe -ArgumentList '/uninstall','/quiet','/norestart' -Wait -PassThru
        if ($p.ExitCode -in 0,3010) { Write-Ok "Uninstalled (exit $($p.ExitCode))" } else { Write-Warn2 "Uninstall exit code $($p.ExitCode)"; $errors++ }
    }
}

# ------------------------------------------------------------------ verify
Write-Step 'Verifying'
$left = Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller
if ($left -and -not $wasThereBefore) { Write-Warn2 "Still present: $($left.PackageFullName -join ', ') (a reboot and re-run usually clears this)"; $errors++ }
else { Write-Ok 'App Installer removed (or was pre-existing and kept)' }

if (-not $WhatIfPreference -and $errors -eq 0 -and $state) {
    Rename-Item $stateFile "rollback-state.used-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
}
Write-Host "`nLog: $logFile"
if ($errors) { Write-Host "$errors step(s) had problems; see log." -ForegroundColor Yellow; Complete-Run 1 }
Write-Host 'Rollback complete.' -ForegroundColor Green
Complete-Run 0
