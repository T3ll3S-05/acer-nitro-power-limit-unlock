# smbus_iin_updater.ps1
# Version: 0.3.0
# Hybrid Update Detector, Windows Toast Notifier & One-Click Release Updater for SmbusIinFix
# Checks GitHub Releases (Faxcon/acer-nitro-power-limit-unlock) - NEVER pulls from main branch.
# Supports Windows PowerShell 5.1 AND PowerShell 7+.
#
# Actions:
#   CheckUpdate         - Query latest GitHub Release and display version comparison
#   CheckAndNotify      - Background check (user-context task); shows one-time Toast per release
#   Update              - Download latest GitHub Release, preserve config/LpcACPIEC.bin, clean & reinstall
#   Register            - Register custom URI protocol (acernitrofix://) & user update-check task
#   Unregister          - Remove update-check task (and URI protocol if owned by this package)
#   DisableUpdateCheck  - Disable background update notifications
#   EnableUpdateCheck   - Re-enable background update notifications
#   HandleUri           - Internal handler invoked by acernitrofix://update/smbusiinfix

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("CheckUpdate", "CheckAndNotify", "Update", "Register", "Unregister", "DisableUpdateCheck", "EnableUpdateCheck", "HandleUri")]
    [string]$Action,

    [string]$Uri = "",
    [switch]$Force,
    [switch]$AutoApprove,
    [switch]$Interactive
)

$ErrorActionPreference = "Stop"
$ScriptVersion  = "0.3.0"
$RepoOwner      = "Faxcon"
$RepoName       = "acer-nitro-power-limit-unlock"
$PackageKey     = "smbusiinfix"
$PackageDisplay = "SmbusIinFix"
$PackageFolder  = "SmbusIinFix"
$InstallDir     = "C:\ProgramData\SmbusIinFix"
$UpdateTaskName = "SmbusIinFix_UpdateCheck"
$StateFile      = Join-Path $InstallDir "update_state.json"
$ConfigFile     = Join-Path $InstallDir "config.json"
$UpdaterLogFile = Join-Path $InstallDir "updater.log"
$AppUserModelId = "AcerNitroPowerFix.SmbusIinFix"

function Write-UpdaterLog {
    param([string]$Message, [string]$Level = "INFO")
    try {
        if (-not (Test-Path $InstallDir)) { return }
        $line = ((Get-Date).ToString("yyyy-MM-dd HH:mm:ss")) + " [$Level] " + $Message
        Add-Content -Path $UpdaterLogFile -Value $line -ErrorAction SilentlyContinue
    } catch { }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

function Read-UpdateState {
    $state = [ordered]@{
        CheckUpdates    = $true
        LastCheckUtc    = ""
        NotifiedVersion = ""
        LatestSeenTag   = ""
    }
    if (Test-Path $StateFile) {
        try {
            $raw = Get-Content -Path $StateFile -Raw | ConvertFrom-Json
            if ($null -ne $raw.CheckUpdates)    { $state.CheckUpdates    = [bool]$raw.CheckUpdates }
            if ($raw.LastCheckUtc)              { $state.LastCheckUtc    = [string]$raw.LastCheckUtc }
            if ($raw.NotifiedVersion)           { $state.NotifiedVersion = [string]$raw.NotifiedVersion }
            if ($raw.LatestSeenTag)             { $state.LatestSeenTag   = [string]$raw.LatestSeenTag }
        } catch { }
    }
    return $state
}

function Save-UpdateState {
    param([hashtable]$State)
    try {
        if (-not (Test-Path $InstallDir)) { return }
        Write-Utf8NoBom -Path $StateFile -Text ($State | ConvertTo-Json -Depth 3)
    } catch { }
}

function Parse-SemVer {
    param([string]$Tag)
    if (-not $Tag) { return $null }
    $clean = $Tag.Trim() -replace '^[vV]', ''
    if ($clean -match '^(\d+\.\d+\.\d+)') {
        return [version]$Matches[1]
    }
    if ($clean -match '^(\d+\.\d+)') {
        return [version]($Matches[1] + ".0")
    }
    return $null
}

function Get-LatestReleaseInfo {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $apiUrl = "https://api.github.com/repos/$RepoOwner/$RepoName/releases/latest"
    $headers = @{ "User-Agent" = "AcerNitroPowerFix-$PackageDisplay/$ScriptVersion"; "Accept" = "application/vnd.github+json" }

    try {
        $rel = Invoke-RestMethod -Uri $apiUrl -Headers $headers -UseBasicParsing -TimeoutSec 15
        if ($rel -and $rel.tag_name) {
            $tag = [string]$rel.tag_name
            $ver = Parse-SemVer -Tag $tag
            $zipUrl = $null
            if ($rel.assets) {
                $zipAsset = $rel.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1
                if ($zipAsset -and $zipAsset.browser_download_url) {
                    $zipUrl = [string]$zipAsset.browser_download_url
                }
            }
            if (-not $zipUrl) {
                $zipUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$tag.zip"
            }
            $htmlUrl = if ($rel.html_url) { [string]$rel.html_url } else { "https://github.com/$RepoOwner/$RepoName/releases/tag/$tag" }
            $body = if ($rel.body) { [string]$rel.body } else { "" }
            return @{
                TagName     = $tag
                Version     = $ver
                DownloadUrl = $zipUrl
                HtmlUrl     = $htmlUrl
                Notes       = $body
                Source      = "GitHubAPI"
            }
        }
    } catch {
        Write-UpdaterLog ("GitHub API check failed, trying redirect fallback: " + $_.Exception.Message) "WARN"
    }

    # Fallback: follow /releases/latest redirect (no API rate limit)
    try {
        $req = [System.Net.HttpWebRequest]::Create("https://github.com/$RepoOwner/$RepoName/releases/latest")
        $req.Method = "HEAD"
        $req.AllowAutoRedirect = $true
        $req.Timeout = 15000
        $req.UserAgent = "AcerNitroPowerFix-$PackageDisplay/$ScriptVersion"
        $resp = $req.GetResponse()
        try {
            $finalUri = $resp.ResponseUri.AbsoluteUri
        } finally {
            $resp.Close()
        }
        if ($finalUri -match '/releases/tag/([^/?#]+)') {
            $tag = $Matches[1]
            $ver = Parse-SemVer -Tag $tag
            return @{
                TagName     = $tag
                Version     = $ver
                DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$tag.zip"
                HtmlUrl     = $finalUri
                Notes       = ""
                Source      = "RedirectFallback"
            }
        }
    } catch {
        Write-UpdaterLog ("Release redirect fallback failed: " + $_.Exception.Message) "WARN"
    }
    return $null
}

function Show-UpdateToast {
    param([string]$CurrentVer, [string]$NewTag, [string]$ReleaseUrl)
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null

        $safeTitle = [System.Security.SecurityElement]::Escape("$PackageDisplay $NewTag Available")
        $safeBody  = [System.Security.SecurityElement]::Escape("Installed: v$CurrentVer. Click Update Now to download and install the latest release (your settings are preserved).")
        $safeUri   = [System.Security.SecurityElement]::Escape("acernitrofix://update/$PackageKey")
        $safeUrl   = [System.Security.SecurityElement]::Escape($ReleaseUrl)

        $xmlString = @"
<toast launch="$safeUri" activationType="protocol">
  <visual>
    <binding template="ToastGeneric">
      <text>$safeTitle</text>
      <text>$safeBody</text>
    </binding>
  </visual>
  <actions>
    <action content="Update Now" arguments="$safeUri" activationType="protocol" />
    <action content="Release Notes" arguments="$safeUrl" activationType="protocol" />
    <action content="Later" arguments="dismiss" activationType="system" />
  </actions>
</toast>
"@
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml($xmlString)
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($AppUserModelId)
        $notifier.Show($toast)
        return $true
    } catch {
        Write-UpdaterLog ("Toast display failed: " + $_.Exception.Message) "WARN"
        return $false
    }
}

function Register-UpdateInfrastructure {
    if (-not (Test-IsAdministrator)) {
        throw "Administrator privileges required to register update protocol and task."
    }

    $installedUpdater = Join-Path $InstallDir "smbus_iin_updater.ps1"
    $psExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"

    # 1. Register AppUserModelId for clean Toast header
    $aumidKey = "HKLM:\SOFTWARE\Classes\AppUserModelId\$AppUserModelId"
    New-Item -Path $aumidKey -Force | Out-Null
    Set-ItemProperty -Path $aumidKey -Name "DisplayName" -Value "$PackageDisplay (Acer Nitro Power Fix)" -Force

    # 2. Register custom URI protocol: acernitrofix://
    $protoRoot = "HKLM:\SOFTWARE\Classes\acernitrofix"
    $cmdKey    = Join-Path $protoRoot "shell\open\command"
    New-Item -Path $cmdKey -Force | Out-Null
    Set-ItemProperty -Path $protoRoot -Name "(Default)" -Value "URL:Acer Nitro Power Fix Updater Protocol" -Force
    Set-ItemProperty -Path $protoRoot -Name "URL Protocol" -Value "" -Force
    $cmdValue = "`"$psExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$installedUpdater`" -Action HandleUri -Uri `"%1`""
    Set-ItemProperty -Path $cmdKey -Name "(Default)" -Value $cmdValue -Force

    # 3. Ensure update_state.json exists and is writable by Users group (so user-context task can record LastCheckUtc/NotifiedVersion)
    $state = Read-UpdateState
    Save-UpdateState -State $state
    try {
        $acl = Get-Acl -Path $StateFile
        $usersSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-545")
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, "Modify", "Allow")
        $acl.SetAccessRule($rule)
        Set-Acl -Path $StateFile -AclObject $acl
    } catch { }

    # 4. Register User-Context Scheduled Task (Session != 0 so Windows Toast notifications are visible)
    $xmlSafeDir    = [System.Security.SecurityElement]::Escape($InstallDir)
    $xmlSafeScript = [System.Security.SecurityElement]::Escape($installedUpdater)

    $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>$PackageDisplay - Periodic GitHub Release update notifier (user-approved updates only).</Description>
    <Author>$PackageDisplay</Author>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <Delay>PT60S</Delay>
    </LogonTrigger>
    <CalendarTrigger>
      <StartBoundary>2026-01-01T12:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByDay>
        <DaysInterval>1</DaysInterval>
      </ScheduleByDay>
    </CalendarTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <GroupId>S-1-5-32-545</GroupId>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>true</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$psExe</Command>
      <Arguments>-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$xmlSafeScript" -Action CheckAndNotify</Arguments>
      <WorkingDirectory>$xmlSafeDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@
    $existing = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $UpdateTaskName -Confirm:$false
    }
    Register-ScheduledTask -TaskName $UpdateTaskName -Xml $taskXml -Force | Out-Null
    Write-Output "Update notifier registered: '$UpdateTaskName' (daily/logon Toast + one-click acernitrofix:// protocol)."
}

function Unregister-UpdateInfrastructure {
    $existing = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $UpdateTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-Item -Path "HKLM:\SOFTWARE\Classes\AppUserModelId\$AppUserModelId" -Recurse -Force -ErrorAction SilentlyContinue

    # Only remove acernitrofix:// protocol if it currently points to this package
    $cmdKey = "HKLM:\SOFTWARE\Classes\acernitrofix\shell\open\command"
    if (Test-Path $cmdKey) {
        $curCmd = (Get-ItemProperty -Path $cmdKey -Name "(Default)" -ErrorAction SilentlyContinue).'(Default)'
        if ($curCmd -like "*$InstallDir*") {
            Remove-Item -Path "HKLM:\SOFTWARE\Classes\acernitrofix" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-PackageUpdate {
    if (-not (Test-IsAdministrator)) {
        throw "Administrator privileges are required to update $PackageDisplay."
    }

    Write-Output "=== $PackageDisplay Updater (Installed: v$ScriptVersion) ==="
    Write-Output "Checking latest GitHub Release ($RepoOwner/$RepoName)..."
    $rel = Get-LatestReleaseInfo
    if (-not $rel -or -not $rel.Version) {
        throw "Could not query latest GitHub Release. Check your internet connection or try again later."
    }

    $localVer = Parse-SemVer -Tag $ScriptVersion
    Write-Output ("Installed version : v{0}" -f $localVer)
    Write-Output ("Latest release    : {0} ({1})" -f $rel.TagName, $rel.HtmlUrl)

    if ((-not $Force) -and ($rel.Version -le $localVer)) {
        Write-Output "$PackageDisplay is already up to date (v$localVer). Use -Force to reinstall."
        return
    }

    if ($rel.Notes) {
        Write-Output ""
        Write-Output "--- Release Notes Preview ---"
        $previewLines = ($rel.Notes -split "`r?`n") | Select-Object -First 15
        foreach ($pl in $previewLines) { Write-Output $pl }
        Write-Output "-----------------------------"
    }

    if (-not $AutoApprove) {
        Write-Output ""
        $ans = Read-Host "Download and install $PackageDisplay $($rel.TagName) (existing settings & LpcACPIEC.bin will be preserved)? [Y/N]"
        if ($ans -notmatch '^(y|yes|e|evet)$') {
            Write-Output "Update cancelled by user."
            return
        }
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stamp     = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $tmpRoot   = Join-Path $env:TEMP ("AcerNitroUpdate_" + $PackageKey + "_" + $stamp)
    $tmpZip    = Join-Path $tmpRoot "release.zip"
    $extractDir = Join-Path $tmpRoot "extracted"
    $backupDir = Join-Path $env:TEMP ("AcerNitroBackup_" + $PackageKey + "_" + $stamp)

    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    New-Item -Path $extractDir -ItemType Directory -Force | Out-Null

    try {
        Write-Output ("Downloading release archive: " + $rel.DownloadUrl)
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $rel.DownloadUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 60

        Write-Output "Extracting release archive..."
        [System.IO.Compression.ZipFile]::ExtractToDirectory($tmpZip, $extractDir)

        $newPkgDirObj = Get-ChildItem -Path $extractDir -Directory -Recurse -Filter $PackageFolder | Select-Object -First 1
        if (-not $newPkgDirObj) {
            throw "Release archive does not contain '$PackageFolder' folder."
        }
        $newPkgDir = $newPkgDirObj.FullName
        $newInstaller = Join-Path $newPkgDir "smbus_iin_ctl.ps1"
        if (-not (Test-Path $newInstaller)) {
            throw "Expected installer not found in release: $newInstaller"
        }

        # 1. Preserve existing configs, LpcACPIEC.bin, and state
        $preservedConfig = $null
        if (Test-Path $ConfigFile) {
            try { $preservedConfig = Get-Content -Path $ConfigFile -Raw | ConvertFrom-Json } catch { }
        }
        $preservedState = Read-UpdateState
        $preservedBlobPath = Join-Path $tmpRoot "LpcACPIEC.bin"
        $curBlob = Join-Path $InstallDir "LpcACPIEC.bin"
        if (Test-Path $curBlob) {
            Copy-Item -Path $curBlob -Destination $preservedBlobPath -Force
        }

        # Package-specific pre-update state capture
        $wasMainTaskDisabled = $false
        if ($PackageKey -eq "smbusiinfix") {
            $t = Get-ScheduledTask -TaskName "SmbusIinFix_Watchdog" -ErrorAction SilentlyContinue
            if ($t -and $t.State -eq "Disabled") { $wasMainTaskDisabled = $true }
        } elseif ($PackageKey -eq "actpfix") {
            $t = Get-ScheduledTask -TaskName "ACTPFix (PawnIO)" -ErrorAction SilentlyContinue
            if ($t -and $t.State -eq "Disabled") { $wasMainTaskDisabled = $true }
            # Legacy v0.2.0 migration: parse TargetValue/DelaySeconds from task arguments if config.json didn't exist
            if ((-not $preservedConfig) -and $t -and $t.Actions) {
                $argStr = [string]$t.Actions[0].Arguments
                $tv = 0x07; $dl = 15; $fc = $false
                if ($argStr -match '-TargetValue\s+(0x[0-9A-Fa-f]+|\d+)') { $tv = [byte]$Matches[1] }
                if ($argStr -match '-DelaySeconds\s+(\d+)') { $dl = [int]$Matches[1] }
                if ($argStr -match '\s-Force(\s|$)') { $fc = $true }
                $preservedConfig = [PSCustomObject]@{ TargetValue = ("0x" + ("{0:X2}" -f $tv)); BootDelaySeconds = $dl; Force = $fc }
            }
        } elseif ($PackageKey -eq "projecthookfix") {
            $t = Get-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" -ErrorAction SilentlyContinue
            if ($t -and $t.State -eq "Disabled") { $wasMainTaskDisabled = $true }
        }

        # 2. Full backup of current installation for automatic rollback on error
        if (Test-Path $InstallDir) {
            Copy-Item -Path $InstallDir -Destination $backupDir -Recurse -Force
        }

        Write-Output "Stopping running services and cleaning previous installation files..."
        try {
            if ($PackageKey -eq "smbusiinfix") {
                $ctl = Join-Path $InstallDir "smbus_iin_ctl.ps1"
                if (Test-Path $ctl) {
                    try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ctl -Action Stop | Out-Null } catch { }
                }
                $t = Get-ScheduledTask -TaskName "SmbusIinFix_Watchdog" -ErrorAction SilentlyContinue
                if ($t) { Unregister-ScheduledTask -TaskName "SmbusIinFix_Watchdog" -Confirm:$false -ErrorAction SilentlyContinue }
            } elseif ($PackageKey -eq "actpfix") {
                $t = Get-ScheduledTask -TaskName "ACTPFix (PawnIO)" -ErrorAction SilentlyContinue
                if ($t) { Unregister-ScheduledTask -TaskName "ACTPFix (PawnIO)" -Confirm:$false -ErrorAction SilentlyContinue }
            } elseif ($PackageKey -eq "projecthookfix") {
                $t = Get-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" -ErrorAction SilentlyContinue
                if ($t) { Unregister-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" -Confirm:$false -ErrorAction SilentlyContinue }
            }

            # Move out of InstallDir if CWD is inside it
            if ((Get-Location).Path -like "$InstallDir*") { Set-Location "$env:SystemDrive\" }

            # Clean old installation directory completely
            if (Test-Path $InstallDir) {
                Remove-Item -Path $InstallDir -Recurse -Force -ErrorAction Stop
            }
            New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null

            # Restore preserved LpcACPIEC.bin before running new installer
            if (Test-Path $preservedBlobPath) {
                Copy-Item -Path $preservedBlobPath -Destination (Join-Path $InstallDir "LpcACPIEC.bin") -Force
            }

            # Run new package installer with preserved settings
            Write-Output "Installing $PackageDisplay $($rel.TagName)..."
            $psExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
            $installArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $newInstaller)

            if ($PackageKey -eq "smbusiinfix") {
                $installArgs += @("-Action", "Install")
                if ($preservedConfig -and $preservedConfig.Profile) {
                    $prof = [string]$preservedConfig.Profile
                    if ($prof -eq "180W") { $prof = "170W" }
                    $installArgs += @("-Profile", $prof)
                }
                if ($preservedConfig -and $preservedConfig.PollIntervalMs) {
                    $installArgs += @("-PollIntervalMs", [string]$preservedConfig.PollIntervalMs)
                }
                if ($preservedConfig -and $preservedConfig.AllowUnsupportedModel) {
                    $installArgs += "-Force"
                }
            } elseif ($PackageKey -eq "actpfix") {
                if ($preservedConfig -and $preservedConfig.TargetValue) {
                    $installArgs += @("-TargetValue", [string]$preservedConfig.TargetValue)
                }
                if ($preservedConfig -and $null -ne $preservedConfig.BootDelaySeconds) {
                    $installArgs += @("-BootDelaySeconds", [string]$preservedConfig.BootDelaySeconds)
                }
                if ($preservedConfig -and $preservedConfig.Force) {
                    $installArgs += "-Force"
                }
            } elseif ($PackageKey -eq "projecthookfix") {
                if ($preservedConfig -and $preservedConfig.TargetValue) {
                    $installArgs += @("-TargetValue", [string]$preservedConfig.TargetValue)
                }
                if ($preservedConfig -and $preservedConfig.Force) {
                    $installArgs += "-Force"
                }
            }

            & $psExe @installArgs
            if ($LASTEXITCODE -ne 0) {
                throw "New installer exited with code $LASTEXITCODE."
            }

            # Restore update_state.json preference and mark this release as installed/notified
            $preservedState.NotifiedVersion = $rel.TagName
            $preservedState.LatestSeenTag   = $rel.TagName
            $preservedState.LastCheckUtc    = ([DateTime]::UtcNow.ToString("o"))
            Save-UpdateState -State $preservedState
            if (-not $preservedState.CheckUpdates) {
                $ut = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
                if ($ut) { Disable-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue | Out-Null }
            }

            # Restore disabled state if user had disabled auto-start prior to update
            if ($wasMainTaskDisabled) {
                if ($PackageKey -eq "smbusiinfix") { Disable-ScheduledTask -TaskName "SmbusIinFix_Watchdog" -ErrorAction SilentlyContinue | Out-Null }
                elseif ($PackageKey -eq "actpfix") { Disable-ScheduledTask -TaskName "ACTPFix (PawnIO)" -ErrorAction SilentlyContinue | Out-Null }
                elseif ($PackageKey -eq "projecthookfix") { Disable-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" -ErrorAction SilentlyContinue | Out-Null }
                Write-Output "Preserved previous Disabled state on main Scheduled Task."
            }

            Write-Output ""
            Write-Output ("SUCCESS: $PackageDisplay updated cleanly to " + $rel.TagName + " (settings preserved).")
        } catch {
            Write-Warning ("Update failed (" + $_.Exception.Message + "). Rolling back previous installation...")
            if (Test-Path $backupDir) {
                if (Test-Path $InstallDir) { Remove-Item -Path $InstallDir -Recurse -Force -ErrorAction SilentlyContinue }
                Copy-Item -Path $backupDir -Destination $InstallDir -Recurse -Force
                Write-Warning "Previous files restored to $InstallDir. Please verify your Scheduled Task."
            }
            throw
        }
    } finally {
        Remove-Item -Path $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- Main Action Dispatcher --------------------------------------------------
try {
    switch ($Action) {
        "CheckUpdate" {
            $rel = Get-LatestReleaseInfo
            if (-not $rel -or -not $rel.Version) {
                Write-Output "Update Check: Unable to reach GitHub Releases (offline or rate-limited)."
                exit 0
            }
            $localVer = Parse-SemVer -Tag $ScriptVersion
            $state = Read-UpdateState
            $state.LastCheckUtc  = ([DateTime]::UtcNow.ToString("o"))
            $state.LatestSeenTag = $rel.TagName
            Save-UpdateState -State $state

            if ($rel.Version -gt $localVer) {
                Write-Output ("[UPDATE AVAILABLE] $PackageDisplay " + $rel.TagName + " is available (installed: v$localVer).")
                Write-Output ("Release page : " + $rel.HtmlUrl)
                Write-Output ("Run update   : powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$InstallDir\smbus_iin_ctl.ps1`" -Action Update")
            } else {
                Write-Output ("Update Check: $PackageDisplay is up to date (installed: v$localVer, latest: " + $rel.TagName + ").")
            }
        }

        "CheckAndNotify" {
            $state = Read-UpdateState
            if (-not $state.CheckUpdates) { exit 0 }

            # Throttle background checks to once per 24 hours (unless -Force)
            if ((-not $Force) -and $state.LastCheckUtc) {
                try {
                    $lastDt = [DateTime]::Parse($state.LastCheckUtc).ToUniversalTime()
                    if (([DateTime]::UtcNow - $lastDt).TotalHours -lt 23.0) { exit 0 }
                } catch { }
            }

            $rel = Get-LatestReleaseInfo
            if (-not $rel -or -not $rel.Version) { exit 0 }

            $localVer = Parse-SemVer -Tag $ScriptVersion
            $state.LastCheckUtc  = ([DateTime]::UtcNow.ToString("o"))
            $state.LatestSeenTag = $rel.TagName

            if (($rel.Version -gt $localVer) -and ($Force -or ($state.NotifiedVersion -ne $rel.TagName))) {
                $shown = Show-UpdateToast -CurrentVer $localVer.ToString() -NewTag $rel.TagName -ReleaseUrl $rel.HtmlUrl
                if ($shown) {
                    $state.NotifiedVersion = $rel.TagName
                    Write-UpdaterLog ("Displayed Toast notification for release " + $rel.TagName)
                }
            }
            Save-UpdateState -State $state
        }

        "Update" {
            Invoke-PackageUpdate
        }

        "Register" {
            Register-UpdateInfrastructure
        }

        "Unregister" {
            if (-not (Test-IsAdministrator)) { throw "Administrator privileges required." }
            Unregister-UpdateInfrastructure
            Write-Output "Update notifier '$UpdateTaskName' removed."
        }

        "DisableUpdateCheck" {
            $state = Read-UpdateState
            $state.CheckUpdates = $false
            Save-UpdateState -State $state
            $ut = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
            if ($ut) { Disable-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue | Out-Null }
            Write-Output "Background update notifications DISABLED for $PackageDisplay."
        }

        "EnableUpdateCheck" {
            $state = Read-UpdateState
            $state.CheckUpdates = $true
            Save-UpdateState -State $state
            $ut = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
            if ($ut) { Enable-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue | Out-Null }
            Write-Output "Background update notifications ENABLED for $PackageDisplay."
        }

        "HandleUri" {
            # Strict allowlist validation to prevent URI injection
            if ($Uri -notmatch '^acernitrofix://update/(smbusiinfix|actpfix|projecthookfix)/?$') {
                Write-UpdaterLog ("Rejected invalid URI: " + $Uri) "WARN"
                exit 1
            }
            $targetPkg = $Matches[1].ToLowerInvariant()
            $targetUpdater = switch ($targetPkg) {
                "smbusiinfix"    { "C:\ProgramData\SmbusIinFix\smbus_iin_updater.ps1" }
                "actpfix"        { Join-Path $env:ProgramData "actpfix\actpfix_updater.ps1" }
                "projecthookfix" { Join-Path $env:ProgramData "projecthookfix\projecthookfix_updater.ps1" }
            }
            if (-not (Test-Path $targetUpdater)) {
                Write-UpdaterLog ("Target updater not found: " + $targetUpdater) "ERROR"
                exit 1
            }
            $psExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
            Start-Process -FilePath $psExe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$targetUpdater`" -Action Update -Interactive"
        }
    }
} catch {
    Write-Error $_
    Write-UpdaterLog ("ERROR ($Action): " + $_.Exception.Message) "ERROR"
    if ($Interactive) {
        Write-Host ""
        Read-Host "Press Enter to close this window"
    }
    exit 1
}

if ($Interactive) {
    Write-Host ""
    Read-Host "Press Enter to close this window"
}
