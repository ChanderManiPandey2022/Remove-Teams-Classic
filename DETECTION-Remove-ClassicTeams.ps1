# Detect Microsoft Teams Classic (any version) - matches Defender TVM evidence
# Checks: per-user files (current + previous + Update.exe), ProgramData installs,
#         per-user registry (HKU Uninstall\Teams + Squirrel Run key, incl. offline profiles),
#         Teams Machine-Wide Installer.
# Run as SYSTEM (Intune: "Run this script using the logged-on credentials" = No)

$ErrorActionPreference = 'SilentlyContinue'
$found = New-Object System.Collections.Generic.List[string]
$skip  = 'Public','Default','Default User','All Users','defaultuser0'

# 1) File-system evidence in every profile
Get-ChildItem 'C:\Users' -Directory -Force | Where-Object { $_.Name -notin $skip } | ForEach-Object {
    $user = $_.Name
    $root = Join-Path $_.FullName 'AppData\Local\Microsoft\Teams'
    foreach ($rel in 'current\Teams.exe','previous\Teams.exe','Update.exe') {
        $p = Join-Path $root $rel
        if (Test-Path $p) {
            $ver = (Get-Item $p -Force).VersionInfo.FileVersion
            $found.Add("$user | file | $p | $ver")
        }
    }
    # Per-machine (admin/VDI) install location
    $pd = "C:\ProgramData\$user\Microsoft\Teams"
    if (Test-Path $pd) { $found.Add("$user | file | $pd") }
}

# 2) Per-user registry evidence (loaded AND offline profiles)
$profiles = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' |
            Where-Object { $_.PSChildName -match '^S-1-5-21-' }

foreach ($p in $profiles) {
    $sid      = $p.PSChildName
    $profPath = (Get-ItemProperty $p.PSPath).ProfileImagePath
    if (-not $profPath) { continue }
    $user     = Split-Path $profPath -Leaf
    $tempName = "TeamsDetect_$($sid -replace '-','_')"
    $loaded   = $false

    if (Test-Path "Registry::HKEY_USERS\$sid") {
        $hive = "Registry::HKEY_USERS\$sid"            # user is signed in - hive already loaded
    } else {
        $dat = Join-Path $profPath 'NTUSER.DAT'
        if (-not (Test-Path $dat)) { continue }
        & reg.exe load "HKU\$tempName" "$dat" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { continue }
        $hive   = "Registry::HKEY_USERS\$tempName"
        $loaded = $true
    }

    $uninst = "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\Teams"
    if (Test-Path $uninst) {
        $dv = (Get-ItemProperty $uninst).DisplayVersion
        $found.Add("$user | registry | HKU\$sid\...\Uninstall\Teams | $dv")
    }

    $run = Get-ItemProperty "$hive\Software\Microsoft\Windows\CurrentVersion\Run" -Name 'com.squirrel.Teams.Teams'
    if ($run) { $found.Add("$user | registry | HKU\$sid\...\Run\com.squirrel.Teams.Teams") }

    if ($loaded) {
        $run = $null; $dv = $null
        [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        & reg.exe unload "HKU\$tempName" 2>$null | Out-Null
    }
}

# 3) Teams Machine-Wide Installer (re-installs Teams Classic for new users)
$mwi = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' |
       Where-Object { $_.DisplayName -like 'Teams Machine-Wide Installer*' }
foreach ($m in $mwi) { $found.Add("(machine-wide) | registry | $($m.PSChildName) | $($m.DisplayVersion)") }

foreach ($dir in "${env:ProgramFiles(x86)}\Teams Installer", "$env:ProgramFiles\Teams Installer") {
    if (Test-Path $dir) { $found.Add("(machine-wide) | file | $dir") }
}

# Result
if ($found.Count -gt 0) {
    Write-Output ("Teams Classic found ($($found.Count)): " + ($found -join ' ;; '))
    exit 1    # Non-compliant -> run remediation
} else {
    Write-Output 'Teams Classic not detected'
    exit 0
}
