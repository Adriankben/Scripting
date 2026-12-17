# Requires: Run as Administrator
# Purpose:
# - Detect NVIDIA GPU
# - If GeForce Experience is installed, uninstall it
# - Download and install latest NVIDIA App from NVIDIA's official page
# - Optionally install latest NVIDIA driver silently if a direct driver EXE URL is supplied
#   (needs 7-Zip installed in Program Files to extract the driver package)

$ErrorActionPreference = 'Stop'

# OPTIONAL:
# Leave blank to skip driver install.
# If you want full unattended driver install, paste the exact NVIDIA driver .exe URL here.
$DriverExeUrl = ""

# Working folder, restricted to SYSTEM and Administrators. Each run uses its own subfolder,
# which is deleted at the end.
$WorkRoot = Join-Path $env:ProgramData "NVIDIA-App-Upgrade"
$RunDir   = $null

# Every downloaded or extracted installer must be validly signed by NVIDIA
$NvidiaSigner = 'O=NVIDIA Corporation(,|$)'
$AdminsSid    = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')

function Write-Log {
    param([string]$Message)
    Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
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

function Initialize-SecureFolder([string]$Path) {
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sidValue in 'S-1-5-18', 'S-1-5-32-544') {
        $sid  = New-Object System.Security.Principal.SecurityIdentifier($sidValue)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    $security.SetOwner($AdminsSid)

    if (-not (Test-Path -LiteralPath $Path)) {
        [void][IO.Directory]::CreateDirectory($Path, $security)
    }

    # Check the folder and everything in it before using it. CreateDirectory also succeeds on an
    # existing folder, so a folder a standard user created first is caught here.
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or (Test-IsReparsePoint $Path)) {
        throw "$Path is not a plain folder. Investigate before running again; nothing was changed."
    }
    $trusted = Get-TrustedOwnerSids
    foreach ($entry in @($Path) + @(Get-TreeEntrySafely $Path)) {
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

function Remove-RunFolder([string]$Path) {
    # Deletes the run folder, but not if it contains a junction or symbolic link
    try {
        if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
        foreach ($entry in @($Path) + @(Get-TreeEntrySafely $Path)) {
            if (Test-IsReparsePoint $entry) {
                Write-Log "Not deleting $Path because it contains a junction or symbolic link ($entry)."
                return
            }
        }
        Remove-Item -LiteralPath $Path -Recurse -Force
    } catch {
        Write-Log "Cleanup of $Path incomplete: $($_.Exception.Message)"
    }
}

function Assert-NvidiaUrl([string]$Url) {
    $uri = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.Host -notmatch '(^|\.)nvidia\.com$') {
        throw "Refusing to download from '$Url'. Only HTTPS links on nvidia.com are allowed."
    }
}

function Assert-NvidiaSignature([string]$Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $subject = if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { '<none>' }
    if ($signature.Status -ne 'Valid' -or $subject -notmatch $NvidiaSigner) {
        throw "Signature check failed for $(Split-Path $Path -Leaf): status $($signature.Status), signer $subject"
    }
    Write-Log "Signature valid (NVIDIA Corporation): $(Split-Path $Path -Leaf)"
}

function Test-NvidiaGpuPresent {
    $gpu = Get-CimInstance Win32_VideoController |
        Where-Object {
            $_.Name -match 'NVIDIA|GeForce|RTX|GTX|Quadro'
        } |
        Select-Object -First 1

    return $gpu
}

function Get-UninstallEntries {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    foreach ($path in $paths) {
        Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
    }
}

function Uninstall-GeForceExperience {
    $apps = Get-UninstallEntries | Where-Object {
        $_.DisplayName -match 'GeForce Experience'
    }

    if (-not $apps) {
        Write-Log "GeForce Experience not found."
        return
    }

    foreach ($app in $apps) {
        Write-Log "Found GeForce Experience: $($app.DisplayName)"

        $uninstall = $app.UninstallString
        if ([string]::IsNullOrWhiteSpace($uninstall)) {
            Write-Log "No uninstall string found for $($app.DisplayName)."
            continue
        }

        Write-Log "Attempting silent uninstall..."

        # MSI uninstall ($uninstallArgs, not $args, which is a PowerShell automatic variable)
        if ($uninstall -match 'MsiExec\.exe') {
            $uninstallArgs = $uninstall -replace '(?i).*MsiExec\.exe', ''
            $uninstallArgs = $uninstallArgs.Trim()

            if ($uninstallArgs -notmatch '/x') {
                $uninstallArgs = $uninstallArgs -replace '(?i)/I', '/X'
            }

            if ($uninstallArgs -notmatch '(?i)/qn') {
                $uninstallArgs += ' /qn /norestart'
            }

            Start-Process -FilePath "msiexec.exe" -ArgumentList $uninstallArgs -Wait -NoNewWindow
        }
        else {
            # EXE uninstall
            $exe = $null
            $uninstallArgs = $null

            if ($uninstall.StartsWith('"')) {
                $parts = $uninstall -split '"'
                $exe = $parts[1]
                $uninstallArgs = ($parts[2..($parts.Length - 1)] -join '"').Trim()
            }
            else {
                $split = $uninstall.Split(' ', 2)
                $exe = $split[0]
                $uninstallArgs = if ($split.Count -gt 1) { $split[1] } else { '' }
            }

            if ($uninstall -match '(?i)NVI2\.DLL') {
                # NVIDIA's installer core (RunDll32 NVI2.DLL,UninstallPackage ...) takes -silent, not /S.
                # -n suppresses the reboot prompt.
                if ($uninstallArgs -notmatch '(?i)(^|\s)-silent(\s|$)') {
                    $uninstallArgs = "$uninstallArgs -silent -n"
                }
            }
            elseif ($uninstallArgs -notmatch '(?i)/quiet|/qn|/s|/silent') {
                # Older standalone uninstallers (NSIS) use /S
                $uninstallArgs = "$uninstallArgs /S"
            }

            Start-Process -FilePath $exe -ArgumentList $uninstallArgs -Wait -NoNewWindow
        }

        Write-Log "Uninstall attempt completed for GeForce Experience."
    }
}

function Get-NvidiaAppDownloadUrl {
    $pageUrl = "https://www.nvidia.com/en-us/software/nvidia-app/"
    Write-Log "Getting NVIDIA App download link from official NVIDIA page..."
    $resp = Invoke-WebRequest -Uri $pageUrl -UseBasicParsing

    # Only accept installer links hosted on nvidia.com
    $patterns = @(
        'https://([A-Za-z0-9-]+\.)*nvidia\.com/nvapp/client/[0-9\.]+/NVIDIA_app_v[0-9\.]+\.exe',
        'https://([A-Za-z0-9-]+\.)*nvidia\.com/nvapp/client/[0-9\.]+/NVIDIA_app_beta_v[0-9\.]+\.exe'
    )

    foreach ($pattern in $patterns) {
        $match = [regex]::Match($resp.Content, $pattern)
        if ($match.Success) {
            return $match.Value
        }
    }

    throw "Could not determine NVIDIA App download URL from official page."
}

function Install-NvidiaApp {
    $appUrl = Get-NvidiaAppDownloadUrl
    Assert-NvidiaUrl $appUrl
    $appExe = Join-Path $RunDir "NVIDIA_App.exe"

    Write-Log "Downloading NVIDIA App..."
    Invoke-WebRequest -Uri $appUrl -OutFile $appExe -UseBasicParsing
    Assert-NvidiaSignature $appExe

    # NVIDIA's installer uses dash switches: -s silent, -noreboot, -noeula
    Write-Log "Installing NVIDIA App silently..."
    Start-Process -FilePath $appExe -ArgumentList "-s -noreboot -noeula" -Wait -NoNewWindow

    Write-Log "NVIDIA App install complete."
}

function Install-NvidiaDriverFromUrl {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url
    )

    Assert-NvidiaUrl $Url

    $driverExe = Join-Path $RunDir "NVIDIA_Driver.exe"
    $extractDir = Join-Path $RunDir "DriverExtract"
    New-Item -ItemType Directory -Path $extractDir -Force | Out-Null

    Write-Log "Downloading NVIDIA driver package..."
    Invoke-WebRequest -Uri $Url -OutFile $driverExe -UseBasicParsing
    Assert-NvidiaSignature $driverExe

    # The driver package is a self-extracting archive with no documented "extract only" switch
    # (running it with -s extracts and then launches the full installer). Extract it with 7-Zip
    # instead: "x" keeps folder structure, -o<dir> sets the output folder (no space), -y answers yes.
    $sevenZip = Join-Path $env:ProgramFiles "7-Zip\7z.exe"
    if (-not (Test-Path -LiteralPath $sevenZip -PathType Leaf)) {
        throw "7-Zip is required to extract the driver package and was not found at $sevenZip."
    }

    Write-Log "Extracting driver package with 7-Zip..."
    $extract = Start-Process -FilePath $sevenZip -ArgumentList @('x', "`"$driverExe`"", "-o`"$extractDir`"", '-y') -Wait -NoNewWindow -PassThru
    if ($extract.ExitCode -ne 0) {
        throw "7-Zip could not extract the driver package (exit code $($extract.ExitCode))."
    }

    # Only the setup.exe extracted into the locked-down run folder is used. Searching shared
    # locations such as C:\NVIDIA is unsafe, as standard users can create files there.
    $setupPath = Join-Path $extractDir "setup.exe"
    if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
        throw "The driver package did not extract setup.exe to $extractDir. Check that the URL points to a standard NVIDIA display driver package."
    }
    Assert-NvidiaSignature $setupPath

    Write-Log "Installing NVIDIA display driver silently..."
    Start-Process -FilePath $setupPath -ArgumentList "-s -n Display.Driver" -Wait -NoNewWindow

    Write-Log "Driver installation complete."
}

# MAIN
Write-Log "Checking for NVIDIA GPU..."
$gpu = Test-NvidiaGpuPresent

if (-not $gpu) {
    Write-Log "No NVIDIA GPU detected. Exiting."
    exit 0
}

Write-Log "Detected NVIDIA GPU: $($gpu.Name)"

$exitCode = 0
try {
    Initialize-SecureFolder $WorkRoot
    $RunDir = Join-Path $WorkRoot ("run-" + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($RunDir)

    Uninstall-GeForceExperience
    Install-NvidiaApp

    if (-not [string]::IsNullOrWhiteSpace($DriverExeUrl)) {
        Install-NvidiaDriverFromUrl -Url $DriverExeUrl
    }
    else {
        Write-Log "Driver URL not supplied. NVIDIA App installed/updated, but driver package install was skipped."
        Write-Log "For fully silent latest driver deployment, supply the direct NVIDIA driver .exe URL."
    }

    Write-Log "Completed."
}
catch {
    Write-Log "FAILED: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Remove-RunFolder $RunDir
}
exit $exitCode