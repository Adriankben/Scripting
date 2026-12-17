# ============================================================================
# LAB USE ONLY - DO NOT RUN IN PRODUCTION
# Turns off Microsoft Defender real-time protection, network file scanning and
# block at first sight, and sets the DisableAntiSpyware policy. Meant only for
# isolated Windows 10 evaluation VMs used as SOC lab targets, e.g. to run
# malware samples or attack tooling that Defender would otherwise block.
# ============================================================================

# Disable real-time protection
Set-MpPreference -DisableRealtimeMonitoring $true

# Disable the scanning of network files
Set-MpPreference -DisableScanningNetworkFiles $true

# Disable the blocking of files at first sight
Set-MpPreference -DisableBlockAtFirstSeen $true

# Disable Windows Defender AntiSpyware
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows Defender" /v DisableAntiSpyware /t REG_DWORD /d 1 /f