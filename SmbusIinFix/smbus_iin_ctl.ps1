# smbus_iin_ctl.ps1
# Version: 0.3.0
# Master management CLI for SmbusIinFix (C:\ProgramData\SmbusIinFix)
#
# Actions:
#   Install            - Verify variant & hardware, install to C:\ProgramData\SmbusIinFix, register task + update notifier, start loop
#   Uninstall          - Stop loop, remove scheduled tasks & URI protocol, delete C:\ProgramData\SmbusIinFix
#   Start              - Start the background loop
#   Stop               - Stop the background loop cleanly
#   DisableAutoStart   - Disable the auto-start scheduled task (boot/logon/wake)
#   EnableAutoStart    - Re-enable the auto-start scheduled task
#   SetProfile         - Switch power profile: 160W (0x1000, default), 170W (0x1100), or 180W (0x1200)
#   Status             - Show daemon, task, active profile, update status, and live hardware telemetry
#   Diagnostic         - Run read-only variant & hardware check without modifying anything
#   CheckUpdate        - Check GitHub Releases for a newer version
#   Update             - Download & install latest GitHub Release (preserves config.json & LpcACPIEC.bin)
#   DisableUpdateCheck - Disable background Windows Toast update notifications
#   EnableUpdateCheck  - Re-enable background Windows Toast update notifications

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Install", "Uninstall", "Start", "Stop", "DisableAutoStart", "EnableAutoStart", "SetProfile", "Status", "Diagnostic", "CheckUpdate", "Update", "DisableUpdateCheck", "EnableUpdateCheck")]
    [string]$Action,

    [ValidateSet("160W", "170W", "180W")]
    [string]$Profile = "160W",

    [int]$PollIntervalMs = 150,
    [switch]$Force,
    [switch]$DisableUpdateCheck
)

$ErrorActionPreference = "Stop"
$ScriptVersion = "0.3.0"

$InstallDir    = "C:\ProgramData\SmbusIinFix"
$TaskName      = "SmbusIinFix_Watchdog"
$SourceDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath    = Join-Path $InstallDir "config.json"
$DaemonScript  = Join-Path $InstallDir "smbus_iin_daemon.ps1"
$TaskScript    = Join-Path $InstallDir "smbus_iin_task.ps1"
$UpdaterScript = Join-Path $InstallDir "smbus_iin_updater.ps1"
$PidFile       = Join-Path $InstallDir "smbus_iin_daemon.pid"
$StopFlagFile  = Join-Path $InstallDir "stop.flag"
$LogFile       = Join-Path $InstallDir "smbus_iin_daemon.log"

$ProfileMap = @{
    "160W" = @{ WordHex = "0x1000"; WordDec = 4096; EffectiveMa = 8192; ApproxWatts = "~160 W DC @ 19.5 V" }
    "170W" = @{ WordHex = "0x1100"; WordDec = 4352; EffectiveMa = 8704; ApproxWatts = "~170 W DC @ 19.5 V" }
    "180W" = @{ WordHex = "0x1200"; WordDec = 4608; EffectiveMa = 9216; ApproxWatts = "~180 W DC @ 19.5 V" }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
    throw "Please run this command in an elevated PowerShell (Run as Administrator)."
}

function Get-AcerNitroVariantInfo {
    $csModel   = ""
    $csSku     = ""
    $prodName  = ""
    $boardProd = ""
    $biosVer   = ""
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
        if ($cs) { $csModel = [string]$cs.Model; $csSku = [string]$cs.SystemSKUNumber }
    } catch { }
    try {
        $csp = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
        if ($csp) { $prodName = [string]$csp.Name }
    } catch { }
    try {
        $bb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue
        if ($bb) { $boardProd = [string]$bb.Product }
    } catch { }
    try {
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue
        if ($bios) { $biosVer = [string]$bios.SMBIOSBIOSVersion }
    } catch { }

    $combined = "$csModel $prodName $csSku $boardProd"
    $variant = ""
    if ($combined -match '(?i)\b(ANV\d{2}S?-[A-Z0-9]+)\b') {
        $variant = $Matches[1].ToUpperInvariant()
    }
    return @{
        Variant   = $variant
        Model     = $csModel.Trim()
        Product   = $prodName.Trim()
        BaseBoard = $boardProd.Trim()
        BiosVer   = $biosVer.Trim()
    }
}

function Assert-SmbusVariantCompatibility {
    param([switch]$AllowOverride)
    $vInfo = Get-AcerNitroVariantInfo
    Write-Output ("Detected system: Model='{0}', BaseBoard='{1}', BIOS='{2}', Variant='{3}'" -f $vInfo.Model, $vInfo.BaseBoard, $vInfo.BiosVer, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }))

    $supported  = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
    $useHook    = @("ANV16-41")
    $useActp    = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
    $factory180 = @("ANV16-A31")

    if ($vInfo.Variant -in $supported) { return }

    $msg = if ($vInfo.Variant -in $useHook) {
        "Detected $($vInfo.Variant) (Compal ProjectHookDxe). Use ProjectHookFix instead of SmbusIinFix!"
    } elseif ($vInfo.Variant -in $useActp) {
        "Detected $($vInfo.Variant) (Quanta EC). Use ACTPFix instead of SmbusIinFix!"
    } elseif ($vInfo.Variant -in $factory180) {
        "Detected $($vInfo.Variant) which ships with factory 180W (ACTP=0x07) - no fix needed."
    } else {
        "System variant '$($vInfo.Variant)' (Model='$($vInfo.Model)') is not in the verified SmbusIinFix list ($($supported -join ', '))."
    }

    if ($AllowOverride) {
        Write-Warning ("Variant check overridden with -Force: " + $msg)
    } else {
        throw ("VARIANT SAFETY ABORT: " + $msg + " Pass -Force only if you have verified TI BQ24780S + 5 mOhm SMPR compatibility.")
    }
}

function Write-ConfigFile {
    param([string]$Prof, [int]$PollMs, [bool]$AllowUnsupported = $false)
    $p = $ProfileMap[$Prof]
    $obj = [ordered]@{
        Profile               = $Prof
        TargetWord            = $p.WordHex
        EffectiveCurrentMa    = $p.EffectiveMa
        PollIntervalMs        = $PollMs
        StandbyIntervalMs     = 1500
        AllowUnsupportedModel = $AllowUnsupported
    }
    $json = $obj | ConvertTo-Json -Depth 3
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, $json, $utf8NoBom)
}

function Get-DaemonProcess {
    if (Test-Path $PidFile) {
        $rawPid = (Get-Content -Path $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($rawPid -match '^\d+$') {
            $proc = Get-Process -Id ([int]$rawPid) -ErrorAction SilentlyContinue
            if ($proc) { return $proc }
        }
    }
    $wmi = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*smbus_iin_daemon.ps1*" -and $_.CommandLine -notlike "*-DiagnosticOnly*" } |
        Select-Object -First 1
    if ($wmi) {
        return Get-Process -Id $wmi.ProcessId -ErrorAction SilentlyContinue
    }
    return $null
}

function Stop-DaemonCleanly {
    $proc = Get-DaemonProcess
    if (Test-Path $InstallDir) {
        Set-Content -Path $StopFlagFile -Value "stop" -Encoding ASCII -Force
    }

    if ($proc) {
        for ($i = 0; $i -lt 30; $i++) {
            if ($proc.HasExited) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    }

    if (Test-Path $PidFile)      { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
    if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
}

function Resolve-UpdaterPath {
    if (Test-Path $UpdaterScript) { return $UpdaterScript }
    $localUpd = Join-Path $SourceDir "smbus_iin_updater.ps1"
    if (Test-Path $localUpd) { return $localUpd }
    throw "smbus_iin_updater.ps1 not found."
}

switch ($Action) {
    "Install" {
        Write-Output "=== Installing SmbusIinFix v$ScriptVersion to $InstallDir ==="
        Assert-SmbusVariantCompatibility -AllowOverride:$Force

        Write-Output "SAFETY WARNING: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Make sure a 180W or 230W barrel adapter is physically connected (do NOT use the stock 135W brick)."
        if (-not (Test-Path $InstallDir)) {
            New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
        }

        Stop-DaemonCleanly

        $filesToCopy = @("smbus_iin_daemon.ps1", "smbus_iin_task.ps1", "smbus_iin_ctl.ps1", "smbus_iin_updater.ps1")
        foreach ($f in $filesToCopy) {
            $src = Join-Path $SourceDir $f
            $dst = Join-Path $InstallDir $f
            if (-not (Test-Path $src)) { throw "Required file missing in source folder: $src" }
            if ($src -ne $dst) { Copy-Item -Path $src -Destination $dst -Force }
        }
        $readmeSrc = Join-Path $SourceDir "README.md"
        if ((Test-Path $readmeSrc) -and ($SourceDir -ne $InstallDir)) {
            Copy-Item -Path $readmeSrc -Destination (Join-Path $InstallDir "README.md") -Force
        }

        $blobSrc = Join-Path $SourceDir "LpcACPIEC.bin"
        $blobDst = Join-Path $InstallDir "LpcACPIEC.bin"
        if ((Test-Path $blobSrc) -and ($blobSrc -ne $blobDst)) {
            Copy-Item -Path $blobSrc -Destination $blobDst -Force
        }

        Write-ConfigFile -Prof $Profile -PollMs $PollIntervalMs -AllowUnsupported:([bool]$Force)
        $pInfo = $ProfileMap[$Profile]
        Write-Output ("Configured profile: {0} ({1} -> {2} mA effective, {3}, poll={4} ms)" -f $Profile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts, $PollIntervalMs)

        Write-Output "Running pre-install hardware diagnostic..."
        $diagArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $DaemonScript, "-DiagnosticOnly")
        if ($Force) { $diagArgs += "-Force" }
        & powershell.exe @diagArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Hardware diagnostic FAILED (exit code $LASTEXITCODE). Auto-start task was NOT registered."
        }

        & $TaskScript -Action Install -InstallDir $InstallDir -TaskName $TaskName

        # Register hybrid update detector (Windows Toast + one-click acernitrofix:// protocol)
        if (Test-Path $UpdaterScript) {
            & $UpdaterScript -Action Register
            if ($DisableUpdateCheck) {
                & $UpdaterScript -Action DisableUpdateCheck
            }
        }

        Start-ScheduledTask -TaskName $TaskName
        Start-Sleep -Seconds 2

        $proc = Get-DaemonProcess
        if ($proc) {
            Write-Output ("SmbusIinFix installed and RUNNING (PID={0})." -f $proc.Id)
        } else {
            Write-Output "WARNING: Task started, but daemon PID not detected yet. Check $LogFile."
        }
    }

    "Uninstall" {
        Write-Output "=== Uninstalling SmbusIinFix ==="
        Stop-DaemonCleanly

        if (Test-Path $TaskScript) {
            & $TaskScript -Action Uninstall -InstallDir $InstallDir -TaskName $TaskName
        } else {
            $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($t) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
        }

        if (Test-Path $UpdaterScript) {
            try { & $UpdaterScript -Action Unregister } catch { }
        } else {
            $ut = Get-ScheduledTask -TaskName "SmbusIinFix_UpdateCheck" -ErrorAction SilentlyContinue
            if ($ut) { Unregister-ScheduledTask -TaskName "SmbusIinFix_UpdateCheck" -Confirm:$false }
        }

        if ((Get-Location).Path -like "$InstallDir*") {
            Set-Location "$env:SystemDrive\"
        }

        if (Test-Path $InstallDir) {
            Remove-Item -Path $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        Write-Output "SmbusIinFix removed. EC automatically restores stock IIN_HOST (0x0CC0 / ~127 W DC, 135 W profile) within one EC cycle (~4-8 s)."
    }

    "Start" {
        if (-not (Test-Path $DaemonScript)) {
            throw "SmbusIinFix is not installed in $InstallDir. Run -Action Install first."
        }
        $proc = Get-DaemonProcess
        if ($proc) {
            Write-Output ("SmbusIinFix loop is already running (PID={0})." -f $proc.Id)
            break
        }
        if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }

        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task -and $task.State -ne "Disabled") {
            Start-ScheduledTask -TaskName $TaskName
            Start-Sleep -Seconds 2
        } else {
            Start-Process -FilePath "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" `
                -ArgumentList "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$DaemonScript`"" `
                -WorkingDirectory $InstallDir -WindowStyle Hidden
            Start-Sleep -Seconds 2
        }

        $proc = Get-DaemonProcess
        if ($proc) {
            Write-Output ("SmbusIinFix loop STARTED (PID={0})." -f $proc.Id)
        } else {
            Write-Output "WARNING: Loop did not stay running (diagnostic may have failed). Check $LogFile."
        }
    }

    "Stop" {
        $proc = Get-DaemonProcess
        Stop-DaemonCleanly
        if ($proc) {
            Write-Output ("SmbusIinFix loop STOPPED (was PID={0}). EC will restore stock 135 W profile within one EC cycle (~4-8 s)." -f $proc.Id)
        } else {
            Write-Output "SmbusIinFix loop was not running."
        }
    }

    "DisableAutoStart" {
        if (-not (Test-Path $TaskScript)) { throw "SmbusIinFix is not installed." }
        & $TaskScript -Action Disable -InstallDir $InstallDir -TaskName $TaskName
    }

    "EnableAutoStart" {
        if (-not (Test-Path $TaskScript)) { throw "SmbusIinFix is not installed." }
        & $TaskScript -Action Enable -InstallDir $InstallDir -TaskName $TaskName
    }

    "SetProfile" {
        if (-not (Test-Path $InstallDir)) { throw "SmbusIinFix is not installed in $InstallDir." }
        $currentPoll = $PollIntervalMs
        $allowUnsup  = $false
        if (Test-Path $ConfigPath) {
            try {
                $existingCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
                if ((-not $PSBoundParameters.ContainsKey("PollIntervalMs")) -and $existingCfg.PollIntervalMs) {
                    $currentPoll = [int]$existingCfg.PollIntervalMs
                }
                if ($null -ne $existingCfg.AllowUnsupportedModel) {
                    $allowUnsup = [bool]$existingCfg.AllowUnsupportedModel
                }
            } catch { }
        }
        Write-ConfigFile -Prof $Profile -PollMs $currentPoll -AllowUnsupported:$allowUnsup
        $pInfo = $ProfileMap[$Profile]
        Write-Output ("Profile set to {0}: IIN_HOST={1} ({2} mA effective, {3})." -f $Profile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts)
        if ($Profile -eq "180W") {
            Write-Output "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Ensure a 230W barrel adapter is physically connected for the 180W profile (~179.7 W DC leaves minimal OCP margin on a 180W brick)."
        } else {
            Write-Output "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Ensure a 180W or 230W barrel adapter is physically connected."
        }
        $proc = Get-DaemonProcess
        if ($proc) {
            Write-Output "Running daemon (PID=$($proc.Id)) will hot-reload the new profile within ~2 seconds."
        } else {
            Write-Output "Daemon is currently stopped. Run -Action Start to apply."
        }
    }

    "Status" {
        Write-Output "=== SmbusIinFix v$ScriptVersion Status ==="
        $vInfo = Get-AcerNitroVariantInfo
        Write-Output ("System      : Model='{0}', Variant='{1}', BIOS='{2}'" -f $vInfo.Model, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }), $vInfo.BiosVer)
        Write-Output "Install Dir : $InstallDir (Exists=$(Test-Path $InstallDir))"
        if (Test-Path $TaskScript) {
            & $TaskScript -Action Status -InstallDir $InstallDir -TaskName $TaskName
        } else {
            Write-Output "Task        : NOT INSTALLED"
        }
        $proc = Get-DaemonProcess
        if ($proc) {
            Write-Output ("Daemon Loop : RUNNING (PID={0})" -f $proc.Id)
        } else {
            Write-Output "Daemon Loop : STOPPED"
        }
        if (Test-Path $ConfigPath) {
            $c = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
            Write-Output ("Config      : Profile={0}, Target={1} ({2} mA effective), Poll={3}ms" -f $c.Profile, $c.TargetWord, $c.EffectiveCurrentMa, $c.PollIntervalMs)
        }
        if (Test-Path $UpdaterScript) {
            try { & $UpdaterScript -Action CheckUpdate } catch { }
        }
        if (Test-Path $DaemonScript) {
            Write-Output "--- Live Hardware Read ---"
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $DaemonScript -DiagnosticOnly
        }
        if (Test-Path $LogFile) {
            Write-Output "--- Last 5 Log Entries ---"
            Get-Content -Path $LogFile -Tail 5
        }
    }

    "Diagnostic" {
        $scriptToRun = if (Test-Path $DaemonScript) { $DaemonScript } else { Join-Path $SourceDir "smbus_iin_daemon.ps1" }
        if (-not (Test-Path $scriptToRun)) { throw "smbus_iin_daemon.ps1 not found." }
        $diagArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptToRun, "-DiagnosticOnly")
        if ($Force) { $diagArgs += "-Force" }
        & powershell.exe @diagArgs
    }

    "CheckUpdate" {
        $upd = Resolve-UpdaterPath
        & $upd -Action CheckUpdate
    }

    "Update" {
        $upd = Resolve-UpdaterPath
        $uArgs = @("-Action", "Update")
        if ($Force) { $uArgs += "-Force" }
        & $upd @uArgs
    }

    "DisableUpdateCheck" {
        $upd = Resolve-UpdaterPath
        & $upd -Action DisableUpdateCheck
    }

    "EnableUpdateCheck" {
        $upd = Resolve-UpdaterPath
        & $upd -Action EnableUpdateCheck
    }
}
