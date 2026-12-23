###################################################################################################################
# Remediate-ClassicTeams
# Removes Classic Microsoft Teams, Teams Machine-Wide Installer
###################################################################################################################

$LogPath = "C:\Windows\Logs"
$LogFile = Join-Path $LogPath "Remediate-ClassicTeams.log"
if (-not (Test-Path $LogPath)) { New-Item -Path $LogPath -ItemType Directory -Force | Out-Null }

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $Line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
    Write-Output $Line
    Add-Content -Path $LogFile -Value $Line
}

$ExcludedProfiles = @("Public", "Default", "Default User", "All Users", "defaultuser0")
$UninstallKeys = @(
    "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)

# Runs $Action against every user's registry hive: uses the live hive for signed-in users,
# loads NTUSER.DAT temporarily for signed-out users and always unloads it safely.
function Invoke-OnEachUserHive {
    param([scriptblock]$Action)

    $Profiles = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue |
                Where-Object { $_.PSChildName -match '^S-1-5-21-' }

    foreach ($P in $Profiles) {
        $Sid      = $P.PSChildName
        $ProfPath = (Get-ItemProperty $P.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
        if (-not $ProfPath) { continue }
        $User     = Split-Path $ProfPath -Leaf
        $TempName = "TeamsFix_$($Sid -replace '-','_')"
        $Loaded   = $false

        if (Test-Path "Registry::HKEY_USERS\$Sid") {
            $Hive = "Registry::HKEY_USERS\$Sid"          # signed in - hive already loaded
        }
        else {
            $Dat = Join-Path $ProfPath 'NTUSER.DAT'
            if (-not (Test-Path $Dat)) { continue }
            & reg.exe load "HKU\$TempName" "$Dat" 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Log "Could not load hive for $User ($Sid)" "WARN"; continue }
            $Hive   = "Registry::HKEY_USERS\$TempName"
            $Loaded = $true
        }

        try   { & $Action $Hive $User $Sid }
        catch { Write-Log "Registry action failed for $User. $_" "ERROR" }
        finally {
            if ($Loaded) {
                [gc]::Collect(); [gc]::WaitForPendingFinalizers()
                & reg.exe unload "HKU\$TempName" 2>$null | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Start-Sleep -Seconds 2
                    [gc]::Collect(); [gc]::WaitForPendingFinalizers()
                    & reg.exe unload "HKU\$TempName" 2>$null | Out-Null
                    if ($LASTEXITCODE -ne 0) { Write-Log "FAILED to unload hive HKU\$TempName for $User" "ERROR" }
                }
            }
        }
    }
}

Write-Log "=== Starting Classic Teams remediation ==="

# ------------------------------------------------------------
# 1) Stop Classic Teams processes only (not other vendors' Update.exe)
# ------------------------------------------------------------
Get-Process -Name "Teams", "Update" -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -match '\\Microsoft\\Teams\\' } |
    ForEach-Object {
        try   { $_ | Stop-Process -Force -ErrorAction Stop; Write-Log "Stopped $($_.Name) (PID $($_.Id)) $($_.Path)" }
        catch { Write-Log "Failed stopping $($_.Name) (PID $($_.Id)). $_" "ERROR" }
    }
Start-Sleep -Seconds 2

# ------------------------------------------------------------
# 2) Teams Machine-Wide Installer
# ------------------------------------------------------------
$Mwi = Get-ItemProperty -Path $UninstallKeys -ErrorAction SilentlyContinue |
       Where-Object { $_.DisplayName -like "Teams Machine-Wide Installer*" }
foreach ($App in $Mwi) {
    try {
        $Code = $App.PSChildName
        Write-Log "Uninstalling $($App.DisplayName) $Code"
        $P = Start-Process msiexec.exe -ArgumentList "/x $Code /qn /norestart" -Wait -PassThru -NoNewWindow
        Write-Log "msiexec exit code: $($P.ExitCode)"
    }
    catch { Write-Log "Failed to uninstall $($App.DisplayName). $_" "ERROR" }
}
if (-not $Mwi) { Write-Log "Teams Machine-Wide Installer not found" }

foreach ($RunKey in "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run",
                    "HKLM:\Software\Microsoft\Windows\CurrentVersion\Run") {
    if (Get-ItemProperty $RunKey -Name "TeamsMachineInstaller" -ErrorAction SilentlyContinue) {
        Remove-ItemProperty $RunKey -Name "TeamsMachineInstaller" -ErrorAction SilentlyContinue
        Write-Log "Removed TeamsMachineInstaller Run value from $RunKey"
    }
}

foreach ($Dir in "${env:ProgramFiles(x86)}\Teams Installer", "$env:ProgramFiles\Teams Installer") {
    if (Test-Path $Dir) {
        Remove-Item $Dir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $Dir) { Write-Log "Could not fully remove $Dir" "WARN" } else { Write-Log "Removed $Dir" }
    }
}

# ------------------------------------------------------------
# 3) Per-user files and shortcuts
# ------------------------------------------------------------
$Shell = New-Object -ComObject WScript.Shell
$UserProfiles = Get-ChildItem "C:\Users" -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notin $ExcludedProfiles }

foreach ($UP in $UserProfiles) {
    foreach ($Dir in (Join-Path $UP.FullName "AppData\Local\Microsoft\Teams"),
                     "C:\ProgramData\$($UP.Name)\Microsoft\Teams") {
        if (Test-Path $Dir) {
            Remove-Item $Dir -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $Dir) { Write-Log "Could not fully remove $Dir" "WARN" } else { Write-Log "Removed $Dir" }
        }
    }

    # Only shortcuts that point at Classic Teams (keeps new Teams shortcuts)
    $LnkDirs = @(
        (Join-Path $UP.FullName "Desktop"),
        (Join-Path $UP.FullName "AppData\Roaming\Microsoft\Windows\Start Menu\Programs"),
        (Join-Path $UP.FullName "AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup")
    )
    foreach ($LD in $LnkDirs) {
        if (-not (Test-Path $LD)) { continue }
        Get-ChildItem $LD -Filter "*.lnk" -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $Target = $Shell.CreateShortcut($_.FullName).TargetPath
                if ($Target -match '\\Microsoft\\Teams\\(Update|current\\Teams)\.exe$') {
                    Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
                    Write-Log "Removed shortcut $($_.FullName)"
                }
            } catch { }
        }
    }
}

# ------------------------------------------------------------
# 4) Per-user registry (signed-in and signed-out users)
# ------------------------------------------------------------
Invoke-OnEachUserHive {
    param($Hive, $User, $Sid)

    $Uninst = "$Hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\Teams"
    if (Test-Path $Uninst) {
        Remove-Item $Uninst -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $Uninst) { Write-Log "Could not remove Uninstall\Teams for $User" "WARN" }
        else                   { Write-Log "Removed Uninstall\Teams for $User ($Sid)" }
    }

    $Run = "$Hive\Software\Microsoft\Windows\CurrentVersion\Run"
    if (Get-ItemProperty $Run -Name "com.squirrel.Teams.Teams" -ErrorAction SilentlyContinue) {
        Remove-ItemProperty $Run -Name "com.squirrel.Teams.Teams" -ErrorAction SilentlyContinue
        Write-Log "Removed Run\com.squirrel.Teams.Teams for $User ($Sid)"
    }
}

# ------------------------------------------------------------
# 5) Final validation - same checks as the detection script
# ------------------------------------------------------------
$Remaining = New-Object System.Collections.Generic.List[string]

if (Get-ItemProperty -Path $UninstallKeys -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like "Teams Machine-Wide Installer*" }) { $Remaining.Add("Machine-Wide Installer (registry)") }
foreach ($Dir in "${env:ProgramFiles(x86)}\Teams Installer", "$env:ProgramFiles\Teams Installer") {
    if (Test-Path $Dir) { $Remaining.Add($Dir) }
}

foreach ($UP in $UserProfiles) {
    $Root = Join-Path $UP.FullName "AppData\Local\Microsoft\Teams"
    foreach ($Rel in 'current\Teams.exe', 'previous\Teams.exe', 'Update.exe') {
        if (Test-Path (Join-Path $Root $Rel)) { $Remaining.Add("$($UP.Name): $Rel") }
    }
    if (Test-Path "C:\ProgramData\$($UP.Name)\Microsoft\Teams") { $Remaining.Add("$($UP.Name): ProgramData Teams") }
}

Invoke-OnEachUserHive {
    param($Hive, $User, $Sid)
    if (Test-Path "$Hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\Teams") { $Remaining.Add("${User}: HKU Uninstall\Teams") }
    if (Get-ItemProperty "$Hive\Software\Microsoft\Windows\CurrentVersion\Run" -Name "com.squirrel.Teams.Teams" -ErrorAction SilentlyContinue) {
        $Remaining.Add("${User}: HKU Run\com.squirrel.Teams.Teams")
    }
}

if ($Remaining.Count -gt 0) {
    Write-Log "Remnants still present: $($Remaining -join '; ')" "WARN"
    exit 1
}
Write-Log "Classic Teams remediation completed successfully"
exit 0
