# smbus_iin_ctl.ps1
# Version: 0.3.1-fork (based on upstream v0.3.0)
# Master management CLI for SmbusIinFix (%ProgramData%\SmbusIinFix)
#
# Actions:
#   Install          - Verify variant & hardware, choose/apply profile, harden folder ACLs, install & start daemon
#   Uninstall        - Stop loop, remove scheduled task (and any legacy updater tasks/URI), delete %ProgramData%\SmbusIinFix
#   Start            - Start the background loop and verify startup diagnostic passes
#   Stop             - Stop the background loop cleanly
#   Restart          - Cleanly stop, restart, and verify the background loop (ideal for wake/reload testing)
#   DisableAutoStart - Disable the auto-start scheduled task (boot/logon/wake)
#   EnableAutoStart  - Re-enable the auto-start scheduled task
#   SetProfile       - Switch power profile (interactive model-aware selector if -Profile omitted)
#   Recommend        - Show detected laptop specs, safe wattage profiles, and adapter requirements (read-only)
#   Status           - Show daemon, task, active profile, model guidance, and live hardware telemetry (no blocking HTTP)
#   Diagnostic       - Run read-only variant & hardware check without modifying anything
#   CheckUpstream    - Read-only check if upstream Faxcon/acer-nitro-power-limit-unlock has a newer release (never overwrites fork)
#   CheckUpdate      - Alias for CheckUpstream (read-only notice; never auto-overwrites fork)

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Install", "Uninstall", "Start", "Stop", "Restart", "DisableAutoStart", "EnableAutoStart", "SetProfile", "Recommend", "Status", "Diagnostic", "CheckUpstream", "CheckUpdate")]
    [string]$Action,

    [ValidateSet("150W", "160W", "170W", "180W")]
    [string]$Profile = "160W",

    [ValidateRange(50, 2000)]
    [int]$PollIntervalMs = 150,

    [switch]$Force,
    [switch]$Interactive,
    [switch]$DisableUpdateCheck  # Deprecated no-op kept for CLI backward compatibility (auto-updater removed in fork)
)

$ErrorActionPreference = "Stop"
$ScriptVersion         = "0.3.1-fork"
$UpstreamBaseVersion   = "0.3.0"
$UpstreamRepo          = "Faxcon/acer-nitro-power-limit-unlock"

$InstallDir    = Join-Path $env:ProgramData "SmbusIinFix"
$TaskName      = "SmbusIinFix_Watchdog"
$SourceDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath    = Join-Path $InstallDir "config.json"
$DaemonScript  = Join-Path $InstallDir "smbus_iin_daemon.ps1"
$TaskScript    = Join-Path $InstallDir "smbus_iin_task.ps1"
$PidFile       = Join-Path $InstallDir "smbus_iin_daemon.pid"
$StopFlagFile  = Join-Path $InstallDir "stop.flag"
$LogFile       = Join-Path $InstallDir "smbus_iin_daemon.log"
$PsExe         = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"

$ProfileOrder = @("150W", "160W", "170W", "180W")
$ProfileMap = @{
    "150W" = @{ WordHex = "0x0F00"; WordDec = 3840; EffectiveMa = 7680; ApproxWatts = "~150 W DC @ 19.5 V"; MinBrick = "180 W"; Summary = "Conservative / lowest VRM & adapter heat" }
    "160W" = @{ WordHex = "0x1000"; WordDec = 4096; EffectiveMa = 8192; ApproxWatts = "~160 W DC @ 19.5 V"; MinBrick = "180 W"; Summary = "Balanced default (~20 W OCP margin on 180 W brick)" }
    "170W" = @{ WordHex = "0x1100"; WordDec = 4352; EffectiveMa = 8704; ApproxWatts = "~170 W DC @ 19.5 V"; MinBrick = "180 W"; Summary = "Max safe for 180 W brick (~10 W OCP margin) / max for slim ANV16S-71" }
    "180W" = @{ WordHex = "0x1200"; WordDec = 4608; EffectiveMa = 9216; ApproxWatts = "~180 W DC @ 19.5 V"; MinBrick = "230 W"; Summary = "Heavy-load zero-drain ceiling (REQUIRES 230 W barrel brick; >180 W blocked)" }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (($Action -notin @("Recommend", "CheckUpstream", "CheckUpdate")) -and (-not (Test-IsAdministrator))) {
    throw "Please run this command in an elevated PowerShell (Run as Administrator)."
}

function Get-AcerNitroVariantInfo {
    $csModel   = ""
    $csSku     = ""
    $prodName  = ""
    $boardProd = ""
    $biosVer   = ""

    # Fast, boot-safe Registry SMBIOS lookup (works even if WMI/Winmgmt is still starting or unavailable)
    try {
        $regBios = Get-ItemProperty -Path "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" -ErrorAction SilentlyContinue
        if ($regBios) {
            if ($regBios.SystemProductName) { $csModel   = [string]$regBios.SystemProductName; $prodName = $csModel }
            if ($regBios.SystemSKU)         { $csSku     = [string]$regBios.SystemSKU }
            if ($regBios.BaseBoardProduct)  { $boardProd = [string]$regBios.BaseBoardProduct }
            if ($regBios.BIOSVersion)       { $biosVer   = [string]$regBios.BIOSVersion }
        }
    } catch { }

    # Fallback to CIM/WMI only for any missing fields
    if (-not $csModel -or -not $csSku) {
        try {
            $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
            if ($cs) {
                if (-not $csModel) { $csModel = [string]$cs.Model }
                if (-not $csSku)   { $csSku   = [string]$cs.SystemSKUNumber }
            }
        } catch { }
    }
    if (-not $prodName) {
        try {
            $csp = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
            if ($csp) { $prodName = [string]$csp.Name }
        } catch { }
    }
    if (-not $boardProd) {
        try {
            $bb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue
            if ($bb) { $boardProd = [string]$bb.Product }
        } catch { }
    }
    if (-not $biosVer) {
        try {
            $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue
            if ($bios) { $biosVer = [string]$bios.SMBIOSBIOSVersion }
        } catch { }
    }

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

function Get-SmbusModelGuidance {
    param([string]$Variant)
    $table = @{
        "ANV16-42" = @{
            Chassis = "16-inch Standard (AMD Ryzen 200 Hawk/Krackan, Compal KH62H/KH62K)"
            GpuTgp = "up to 95W (RTX 5050/5060/5070)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "180W"
            MaxSafeWord = [uint16]0x1200
            Max180BrickProfile = "170W"
            SlimChassis = $false
            Notes = "160W/170W safe with 180W brick; 180W (0x1200) requires 230W brick for safe OCP headroom. >180W (e.g. 230W) is blocked to protect the 135W-class motherboard DC-in stage."
        }
        "ANV16-61" = @{
            Chassis = "16-inch Standard (AMD Ryzen AI 300 Strix/Krackan, Compal KH62H/KH62K)"
            GpuTgp = "85-95W (RTX 4050/4060/5050/5060/5070)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "180W"
            MaxSafeWord = [uint16]0x1200
            Max180BrickProfile = "170W"
            SlimChassis = $false
            Notes = "Shares KH62H/KH62K board design with ANV16-42. Use 160W/170W on 180W brick, or 180W only with 230W brick. >180W is blocked."
        }
        "ANV17-41" = @{
            Chassis = "17-inch Standard (AMD Hawk/Krackan, Compal KH62H/KH62K)"
            GpuTgp = "85-95W (RTX 4050/5050/5060/5070)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "180W"
            MaxSafeWord = [uint16]0x1200
            Max180BrickProfile = "170W"
            SlimChassis = $false
            Notes = "Byte-identical EC to ANV16-42 with larger 17-inch cooling. 160W/170W for 180W brick; 180W requires 230W brick. >180W is blocked."
        }
        "ANV17-61" = @{
            Chassis = "17-inch Standard (AMD Strix/Krackan, Compal KH62H/KH62K)"
            GpuTgp = "85-95W (RTX 4050/5050/5060/5070)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "180W"
            MaxSafeWord = [uint16]0x1200
            Max180BrickProfile = "170W"
            SlimChassis = $false
            Notes = "Byte-identical EC to ANV16-42 with larger 17-inch cooling. 160W/170W for 180W brick; 180W requires 230W brick. >180W is blocked."
        }
        "ANV16-71" = @{
            Chassis = "16-inch Standard (Intel Raptor Lake-HX, Compal KH62T)"
            GpuTgp = "85W (RTX 4060)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "180W"
            MaxSafeWord = [uint16]0x1200
            Max180BrickProfile = "170W"
            SlimChassis = $false
            Notes = "High-wattage Intel HX CPU can pull heavy combined loads. Use 160W/170W on 180W brick, or 180W with 230W brick. >180W is blocked."
        }
        "ANV16S-71" = @{
            Chassis = "16-inch SLIM ~20mm (Intel Core H, Compal KH63U)"
            GpuTgp = "85W (RTX 5050/5060/5070)"
            StockBrick = "135W"
            RecommendedProfile = "160W"
            MaxSafeProfile = "170W"
            MaxSafeWord = [uint16]0x1100
            Max180BrickProfile = "170W"
            SlimChassis = $true
            Notes = "SLIM CHASSIS WARNING: Tighter 20mm VRM/thermal envelope. Recommended 150W-160W, max recommended 170W (0x1100). 180W requires -Force + 230W brick + cooling pad."
        }
    }
    if ($Variant -and $table.ContainsKey($Variant)) {
        return $table[$Variant]
    }
    return @{
        Chassis = "Unlisted / Custom Compal Variant"
        GpuTgp = "Unknown"
        StockBrick = "135W"
        RecommendedProfile = "160W"
        MaxSafeProfile = "170W"
        MaxSafeWord = [uint16]0x1100
        Max180BrickProfile = "170W"
        SlimChassis = $false
        Notes = "Unlisted model: conservatively capped at 170W unless overridden with -Force."
    }
}

function Show-ModelRecommendationBanner {
    param([hashtable]$VariantInfo, [hashtable]$Guidance)
    $varLabel = if ($VariantInfo.Variant) { $VariantInfo.Variant } else { "UNKNOWN" }
    Write-Output ""
    Write-Output "=== Hardware & Safe Power Limit Guidance ($varLabel) ==="
    Write-Output ("Detected Model : {0} (BIOS {1})" -f $VariantInfo.Model, $VariantInfo.BiosVer)
    Write-Output ("Platform       : {0}" -f $Guidance.Chassis)
    Write-Output ("GPU TGP Class  : {0} | Stock Brick: {1}" -f $Guidance.GpuTgp, $Guidance.StockBrick)
    Write-Output ("Recommended    : {0} (default) | Max for 180W brick: {1} | Model Ceiling: {2}" -f $Guidance.RecommendedProfile, $Guidance.Max180BrickProfile, $Guidance.MaxSafeProfile)
    Write-Output ("Safety Note    : {0}" -f $Guidance.Notes)
    Write-Output "Hard Limit     : Profiles >180W (such as 230W) are intentionally DISABLED in SmbusIinFix to protect 135W-class boards."
    Write-Output ""
}

function Select-ProfileInteractive {
    param([hashtable]$VariantInfo, [hashtable]$Guidance, [string]$DefaultProfile = "160W")
    Write-Host "Select a power limit profile (TI BQ24780S IIN_HOST @ 5 mOhm shunt):"
    for ($i = 0; $i -lt $ProfileOrder.Count; $i++) {
        $name = $ProfileOrder[$i]
        $p    = $ProfileMap[$name]
        $tags = @()
        if ($name -eq $Guidance.RecommendedProfile) { $tags += "RECOMMENDED DEFAULT" }
        if ($name -eq "170W") { $tags += "MAX FOR 180W BRICK" }
        if ($name -eq "180W") {
            if ($Guidance.SlimChassis) { $tags += "NOT RECOMMENDED - SLIM CHASSIS / REQUIRES -Force + 230W BRICK" }
            else { $tags += "230W BRICK REQUIRED" }
        }
        $tagStr = if ($tags.Count -gt 0) { " [" + ($tags -join " | ") + "]" } else { "" }
        Write-Host ("  [{0}] {1,-4} ({2}, {3} mA, {4}) | Min Brick: {5}{6}" -f ($i + 1), $name, $p.WordHex, $p.EffectiveMa, $p.ApproxWatts, $p.MinBrick, $tagStr)
        Write-Host ("      -> {0}" -f $p.Summary)
    }
    Write-Host ""
    Write-Host "WARNING: Never run sustained heavy gaming/stress loads while the battery is actively charging."

    $defaultIdx = [Array]::IndexOf($ProfileOrder, $DefaultProfile) + 1
    if ($defaultIdx -lt 1) { $defaultIdx = 2 }

    while ($true) {
        $ans = Read-Host ("Choose profile [1-{0}] (Enter = {1} [{2}])" -f $ProfileOrder.Count, $defaultIdx, $ProfileOrder[$defaultIdx - 1])
        if ([string]::IsNullOrWhiteSpace($ans)) {
            return $ProfileOrder[$defaultIdx - 1]
        }
        $trim = $ans.Trim().ToUpperInvariant()
        if ($trim -in $ProfileOrder) {
            return $trim
        }
        $num = 0
        if ([int]::TryParse($trim, [ref]$num) -and $num -ge 1 -and $num -le $ProfileOrder.Count) {
            return $ProfileOrder[$num - 1]
        }
        Write-Host "Invalid selection. Enter 1-4 or a profile name (150W, 160W, 170W, 180W)."
    }
}

function Assert-ProfileAllowedForModel {
    param([string]$SelectedProfile, [hashtable]$Guidance, [switch]$AllowOverride)
    $p = $ProfileMap[$SelectedProfile]
    if ([uint16]$p.WordDec -gt $Guidance.MaxSafeWord) {
        $msg = "Profile $SelectedProfile ($($p.WordHex), $($p.ApproxWatts)) exceeds the recommended ceiling ($($Guidance.MaxSafeProfile)) for $($Guidance.Chassis)."
        if ($AllowOverride) {
            Write-Warning ("HIGH-POWER OVERRIDE (-Force): " + $msg + " Ensure a 230W barrel adapter and active cooling!")
            return $true
        } else {
            throw ("MODEL SAFETY ABORT: " + $msg + " Use $($Guidance.MaxSafeProfile) or lower, or pass -Force only if you have a 230W brick and active cooling.")
        }
    }
    return $false
}

function Assert-SmbusVariantCompatibility {
    param([switch]$AllowOverride)
    $vInfo = Get-AcerNitroVariantInfo
    Write-Host ("Detected system: Model='{0}', BaseBoard='{1}', BIOS='{2}', Variant='{3}'" -f $vInfo.Model, $vInfo.BaseBoard, $vInfo.BiosVer, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }))

    $supported  = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
    $useHook    = @("ANV16-41")
    $useActp    = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
    $factory180 = @("ANV16-A31")

    if ($vInfo.Variant -in $supported) { return $vInfo }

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
        return $vInfo
    } else {
        throw ("VARIANT SAFETY ABORT: " + $msg + " Pass -Force only if you have verified TI BQ24780S + 5 mOhm SMPR compatibility.")
    }
}

function Protect-InstallDirectoryAcl {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return }
    try {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        $prop    = [System.Security.AccessControl.PropagationFlags]::None

        $sysSid   = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
        $adminSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
        $usersSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-545")

        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid,   "FullControl",    $inherit, $prop, "Allow")))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, "FullControl",    $inherit, $prop, "Allow")))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, "ReadAndExecute", $inherit, $prop, "Allow")))

        Set-Acl -Path $Path -AclObject $acl
    } catch {
        Write-Warning ("Could not harden NTFS ACLs on {0}: {1}" -f $Path, $_.Exception.Message)
    }
}

function Remove-LegacyUpstreamUpdaterArtifacts {
    $ut = Get-ScheduledTask -TaskName "SmbusIinFix_UpdateCheck" -ErrorAction SilentlyContinue
    if ($ut) {
        Unregister-ScheduledTask -TaskName "SmbusIinFix_UpdateCheck" -Confirm:$false -ErrorAction SilentlyContinue
        Write-Output "Removed legacy upstream task 'SmbusIinFix_UpdateCheck'."
    }
    Remove-Item -Path "HKLM:\SOFTWARE\Classes\AppUserModelId\AcerNitroPowerFix.SmbusIinFix" -Recurse -Force -ErrorAction SilentlyContinue
    $cmdKey = "HKLM:\SOFTWARE\Classes\acernitrofix\shell\open\command"
    if (Test-Path $cmdKey) {
        $curCmd = (Get-ItemProperty -Path $cmdKey -Name "(Default)" -ErrorAction SilentlyContinue).'(Default)'
        if ($curCmd -like "*SmbusIinFix*") {
            Remove-Item -Path "HKLM:\SOFTWARE\Classes\acernitrofix" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($legacyFile in @("smbus_iin_updater.ps1", "update_state.json", "updater.log")) {
        $fp = Join-Path $InstallDir $legacyFile
        if (Test-Path $fp) { Remove-Item -Path $fp -Force -ErrorAction SilentlyContinue }
    }
}

function Write-ConfigFile {
    param(
        [string]$Prof,
        [int]$PollMs,
        [int]$StandbyMs = 1500,
        [bool]$AllowUnsupported = $false,
        [bool]$AllowHighPower = $false
    )
    $p = $ProfileMap[$Prof]
    $obj = [ordered]@{
        Profile                = $Prof
        TargetWord             = $p.WordHex
        EffectiveCurrentMa     = $p.EffectiveMa
        PollIntervalMs         = $PollMs
        StandbyIntervalMs      = $StandbyMs
        AllowUnsupportedModel  = $AllowUnsupported
        AllowHighPowerOverride = $AllowHighPower
    }
    $json = $obj | ConvertTo-Json -Depth 3
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    # Atomic write via temp file (with brief retry in case daemon is mid-read during hot-reload)
    $tmpPath = $ConfigPath + ".tmp." + [Guid]::NewGuid().ToString("N")
    [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
    try {
        for ($mvTry = 1; $mvTry -le 4; $mvTry++) {
            try {
                Move-Item -Path $tmpPath -Destination $ConfigPath -Force -ErrorAction Stop
                break
            } catch {
                if ($mvTry -eq 4) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } finally {
        if (Test-Path $tmpPath) { Remove-Item -Path $tmpPath -Force -ErrorAction SilentlyContinue }
    }
}

function Get-DaemonProcesses {
    $matched   = @()
    $seenIds   = @{}
    $cimFailed = $false

    # Primary: verify process name AND command line via Win32_Process (immune to PID reuse)
    try {
        $wmiProcs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -like "*smbus_iin_daemon.ps1*" -and $_.CommandLine -notlike "*-DiagnosticOnly*" }

        foreach ($w in $wmiProcs) {
            if (-not $seenIds.ContainsKey([int]$w.ProcessId)) {
                $proc = Get-Process -Id ([int]$w.ProcessId) -ErrorAction SilentlyContinue
                if ($proc) {
                    $seenIds[[int]$w.ProcessId] = $true
                    $matched += $proc
                }
            }
        }
    } catch {
        $cimFailed = $true
    }

    # Safe fallback ONLY if CIM/WMI itself failed: validate PidFile PID + process name + start-time window
    if ($cimFailed -and (Test-Path $PidFile)) {
        try {
            $pidItem = Get-Item -Path $PidFile -ErrorAction Stop
            $rawPid  = (Get-Content -Path $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($rawPid -match '^\d+$') {
                $proc = Get-Process -Id ([int]$rawPid) -ErrorAction SilentlyContinue
                if ($proc -and ($proc.ProcessName -in @("powershell", "pwsh"))) {
                    $deltaSec = [Math]::Abs(($proc.StartTime.ToUniversalTime() - $pidItem.LastWriteTimeUtc).TotalSeconds)
                    if ($deltaSec -lt 60.0) {
                        $matched += $proc
                    }
                }
            }
        } catch { }
    }

    # Clean up stale PID file only when CIM succeeded and confirmed zero matching daemons
    if ((-not $cimFailed) -and (Test-Path $PidFile) -and ($matched.Count -eq 0)) {
        Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue
    }
    return $matched
}

function Start-DaemonAndVerify {
    param([int]$TimeoutMs = 8000)
    if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
    if (Test-Path $PidFile)      { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -ne "Disabled") {
        Start-ScheduledTask -TaskName $TaskName
    } else {
        Start-Process -FilePath $PsExe `
            -ArgumentList "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$DaemonScript`"" `
            -WorkingDirectory $InstallDir -WindowStyle Hidden
    }

    # Wait until daemon process is alive AND has written its live PID file (meaning startup diagnostic passed)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $sawProcess = $false
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        Start-Sleep -Milliseconds 250
        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            $sawProcess = $true
            if (Test-Path $PidFile) {
                $rawPid = (Get-Content -Path $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($rawPid -match '^\d+$') {
                    $live = $procs | Where-Object { $_.Id -eq [int]$rawPid } | Select-Object -First 1
                    if ($live) {
                        return @{ Started = $true; VerifiedReady = $true; Process = $live }
                    }
                }
            }
        } elseif ($sawProcess) {
            # Process spawned and exited early (startup diagnostic likely failed)
            return @{ Started = $false; VerifiedReady = $false; Process = $null }
        }
    }

    $finalProcs = @(Get-DaemonProcesses)
    if ($finalProcs.Count -gt 0) {
        return @{ Started = $true; VerifiedReady = $false; Process = $finalProcs[0] }
    }
    return @{ Started = $false; VerifiedReady = $false; Process = $null }
}

function Stop-DaemonCleanly {
    $procs = @(Get-DaemonProcesses)
    if (Test-Path $InstallDir) {
        Set-Content -Path $StopFlagFile -Value "stop" -Encoding ASCII -Force
    }

    if ($procs.Count -gt 0) {
        for ($i = 0; $i -lt 50; $i++) {
            $stillAlive = @($procs | Where-Object { -not $_.HasExited })
            if ($stillAlive.Count -eq 0) { break }
            Start-Sleep -Milliseconds 100
        }
        foreach ($p in $procs) {
            if (-not $p.HasExited) {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    }

    if (Test-Path $PidFile)      { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
    if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
}

function Invoke-UpstreamReleaseCheck {
    Write-Output ("=== Upstream Release Check (Read-Only | Fork v{0} based on upstream v{1}) ===" -f $ScriptVersion, $UpstreamBaseVersion)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tag = $null
    $htmlUrl = $null

    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$UpstreamRepo/releases/latest" `
            -Headers @{ "User-Agent" = "SmbusIinFix-Fork/$ScriptVersion"; "Accept" = "application/vnd.github+json" } `
            -UseBasicParsing -TimeoutSec 10
        if ($rel -and $rel.tag_name) {
            $tag = [string]$rel.tag_name
            $htmlUrl = if ($rel.html_url) { [string]$rel.html_url } else { "https://github.com/$UpstreamRepo/releases/tag/$tag" }
        }
    } catch {
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://github.com/$UpstreamRepo/releases/latest")
            $req.Method = "HEAD"
            $req.AllowAutoRedirect = $true
            $req.Timeout = 10000
            $req.UserAgent = "SmbusIinFix-Fork/$ScriptVersion"
            $resp = $req.GetResponse()
            try { $finalUri = $resp.ResponseUri.AbsoluteUri } finally { $resp.Close() }
            if ($finalUri -match '/releases/tag/([^/?#]+)') {
                $tag = $Matches[1]
                $htmlUrl = $finalUri
            }
        } catch { }
    }

    if (-not $tag) {
        Write-Output "Unable to reach GitHub ($UpstreamRepo) - offline or rate-limited."
        return
    }

    $cleanTag = ($tag.Trim() -replace '^[vV]', '')
    $upVer = $null
    if ($cleanTag -match '^(\d+\.\d+\.\d+)') { $upVer = [version]$Matches[1] }
    elseif ($cleanTag -match '^(\d+\.\d+)') { $upVer = [version]($Matches[1] + ".0") }
    $baseVer = [version]$UpstreamBaseVersion

    if ($upVer -and ($upVer -gt $baseVer)) {
        Write-Output ("[UPSTREAM RELEASE AVAILABLE] Upstream {0} published {1} (your fork is based on v{2})." -f $UpstreamRepo, $tag, $UpstreamBaseVersion)
        Write-Output ("Release page : {0}" -f $htmlUrl)
        Write-Output "NOTE: Auto-update is disabled in this fork so your local fixes & 180W profile are never overwritten. Review and merge upstream changes manually if desired."
    } else {
        Write-Output ("Upstream {0} latest release is {1} (matches fork base v{2})." -f $UpstreamRepo, $tag, $UpstreamBaseVersion)
    }
}

function Show-ProfileSafetyWarning {
    param([string]$SelectedProfile, [hashtable]$Guidance)
    if ($SelectedProfile -eq "180W") {
        Write-Output "SAFETY WARNING (180W / 0x1200): EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). A 230W barrel adapter is REQUIRED for 180W (~179.7 W DC leaves almost zero OCP margin on a 180W brick)."
    } else {
        Write-Output ("SAFETY WARNING ({0}): EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Ensure at least a {1} barrel adapter is physically connected (do NOT use the stock 135W brick)." -f $SelectedProfile, $ProfileMap[$SelectedProfile].MinBrick)
    }
    if ($Guidance.SlimChassis) {
        Write-Output "SLIM CHASSIS NOTE: Monitor VRM/CPU/GPU temperatures and use a cooling pad or rear elevation."
    }
}

$IsInteractiveShell = [Environment]::UserInteractive -and (@([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' }).Count -eq 0)

switch ($Action) {
    "Recommend" {
        $vInfo = Get-AcerNitroVariantInfo
        $smbusModels = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
        $actp180Only = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV15-51", "ANV15-52", "ANV16S-41", "ANV16S-61", "ANV17-I31")

        if ($vInfo.Variant -eq "ANV16-41") {
            Write-Output ("Detected {0} (Compal ProjectHookDxe, GPU TGP up to 85W, stock 135W brick)." -f $vInfo.Variant)
            Write-Output "Applicable Fix : ProjectHookFix (NOT SmbusIinFix!)"
            Write-Output "Recommended    : 0x08 (180W) for 180W bricks, or 0x0A (230W, original BIOS 1.04) ONLY with a 230W brick."
            break
        } elseif ($vInfo.Variant -eq "ANV16-72") {
            Write-Output ("Detected {0} (Quanta ZPI EC, GPU TGP 75-85W, stock 135W brick)." -f $vInfo.Variant)
            Write-Output "Applicable Fix : ACTPFix (NOT SmbusIinFix!)"
            Write-Output "Recommended    : 0x07 (180W) default; 0x08 (230W) optional ONLY with a 230W+ brick."
            break
        } elseif ($vInfo.Variant -in $actp180Only) {
            Write-Output ("Detected {0} (Quanta EC, stock 135W brick)." -f $vInfo.Variant)
            Write-Output "Applicable Fix : ACTPFix (NOT SmbusIinFix!)"
            Write-Output "Recommended    : 0x07 (180W) ONLY (0x08 / 230W is blocked without -Force on compact/slim/untested models)."
            if ($vInfo.Variant -eq "ANV17-I31") {
                Write-Output "Note           : Run actpfix_pawnio.ps1 -ReadOnly first on ANV17-I31 to verify EC[0x6D]."
            }
            break
        } elseif ($vInfo.Variant -eq "ANV16-A31") {
            Write-Output "Detected ANV16-A31 - ships with factory 180W (ACTP=0x07). No fix needed."
            break
        }

        $guidance = Get-SmbusModelGuidance -Variant $vInfo.Variant
        Show-ModelRecommendationBanner -VariantInfo $vInfo -Guidance $guidance
        if ($vInfo.Variant -notin $smbusModels) {
            Write-Output "WARNING: Detected variant is not in the verified SmbusIinFix list. Run -Action Diagnostic before installing."
        }
        Write-Output "Available SmbusIinFix profiles:"
        foreach ($name in $ProfileOrder) {
            $p = $ProfileMap[$name]
            $allowed = if ([uint16]$p.WordDec -le $guidance.MaxSafeWord) { "Allowed" } else { "Requires -Force" }
            Write-Output ("  {0,-4} -> {1} ({2} mA, {3}) | Min Brick: {4} | {5} | {6}" -f $name, $p.WordHex, $p.EffectiveMa, $p.ApproxWatts, $p.MinBrick, $allowed, $p.Summary)
        }
    }

    "Install" {
        Write-Output "=== Installing SmbusIinFix v$ScriptVersion to $InstallDir ==="
        $vInfo    = Assert-SmbusVariantCompatibility -AllowOverride:$Force
        $guidance = Get-SmbusModelGuidance -Variant $vInfo.Variant

        Show-ModelRecommendationBanner -VariantInfo $vInfo -Guidance $guidance
        $selectedProfile = $Profile
        if (($Interactive -or (-not $PSBoundParameters.ContainsKey("Profile"))) -and $IsInteractiveShell) {
            $selectedProfile = Select-ProfileInteractive -VariantInfo $vInfo -Guidance $guidance -DefaultProfile $guidance.RecommendedProfile
        }

        $highPowerOverride = Assert-ProfileAllowedForModel -SelectedProfile $selectedProfile -Guidance $guidance -AllowOverride:$Force
        Show-ProfileSafetyWarning -SelectedProfile $selectedProfile -Guidance $guidance

        if (-not (Test-Path $InstallDir)) {
            New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
        }

        Stop-DaemonCleanly
        Remove-LegacyUpstreamUpdaterArtifacts

        $filesToCopy = @("smbus_iin_daemon.ps1", "smbus_iin_task.ps1", "smbus_iin_ctl.ps1")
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

        # Preserve custom StandbyIntervalMs if reinstalling over an existing config
        $standbyMs = 1500
        if (Test-Path $ConfigPath) {
            try {
                $oldCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
                if ($oldCfg.StandbyIntervalMs -and [int]$oldCfg.StandbyIntervalMs -ge 500 -and [int]$oldCfg.StandbyIntervalMs -le 10000) {
                    $standbyMs = [int]$oldCfg.StandbyIntervalMs
                }
            } catch { }
        }

        Write-ConfigFile -Prof $selectedProfile -PollMs $PollIntervalMs -StandbyMs $standbyMs -AllowUnsupported:([bool]$Force) -AllowHighPower:$highPowerOverride
        Protect-InstallDirectoryAcl -Path $InstallDir

        $pInfo = $ProfileMap[$selectedProfile]
        Write-Output ("Configured profile: {0} ({1} -> {2} mA effective, {3}, poll={4} ms)" -f $selectedProfile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts, $PollIntervalMs)

        Write-Output "Running pre-install hardware diagnostic..."
        $diagArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $DaemonScript, "-DiagnosticOnly")
        if ($Force) { $diagArgs += "-Force" }
        & $PsExe @diagArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Hardware diagnostic FAILED (exit code $LASTEXITCODE). Auto-start task was NOT registered."
        }

        & $TaskScript -Action Install -InstallDir $InstallDir -TaskName $TaskName

        $startRes = Start-DaemonAndVerify -TimeoutMs 10000
        if ($startRes.VerifiedReady) {
            Write-Output ("SmbusIinFix installed and RUNNING (PID={0}, startup diagnostic passed)." -f $startRes.Process.Id)
        } elseif ($startRes.Started) {
            Write-Output ("SmbusIinFix installed and STARTING (PID={0}, still initializing). Check $LogFile." -f $startRes.Process.Id)
        } else {
            Write-Output "WARNING: Task started, but daemon did not stay running. Check $LogFile."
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

        Remove-LegacyUpstreamUpdaterArtifacts

        if ((Get-Location).Path -like "$InstallDir*") {
            Set-Location "$env:SystemDrive\"
        }

        if (Test-Path $InstallDir) {
            for ($r = 0; $r -lt 5; $r++) {
                try {
                    Remove-Item -Path $InstallDir -Recurse -Force -ErrorAction Stop
                    break
                } catch {
                    Start-Sleep -Milliseconds 200
                }
            }
            if (Test-Path $InstallDir) {
                Write-Warning "Some files in $InstallDir could not be removed (file in use). Close any open logs/editors and delete the folder manually."
            }
        }

        Write-Output "SmbusIinFix removed. EC automatically restores stock IIN_HOST (0x0CC0 / ~127 W DC, 135 W profile) within one EC cycle (~4-8 s)."
    }

    "Start" {
        if (-not (Test-Path $DaemonScript)) {
            throw "SmbusIinFix is not installed in $InstallDir. Run -Action Install first."
        }
        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            Write-Output ("SmbusIinFix loop is already running (PID={0}). Use -Action Restart for a clean restart." -f $procs[0].Id)
            break
        }
        $startRes = Start-DaemonAndVerify -TimeoutMs 10000
        if ($startRes.VerifiedReady) {
            Write-Output ("SmbusIinFix loop STARTED (PID={0}, startup diagnostic passed)." -f $startRes.Process.Id)
        } elseif ($startRes.Started) {
            Write-Output ("SmbusIinFix loop STARTING (PID={0}). Check $LogFile." -f $startRes.Process.Id)
        } else {
            Write-Output "WARNING: Loop did not stay running (diagnostic may have failed). Check $LogFile."
        }
    }

    "Stop" {
        $procs = @(Get-DaemonProcesses)
        Stop-DaemonCleanly
        if ($procs.Count -gt 0) {
            $pidList = ($procs | ForEach-Object { $_.Id }) -join ", "
            Write-Output ("SmbusIinFix loop STOPPED (was PID={0}). EC will restore stock 135 W profile within one EC cycle (~4-8 s)." -f $pidList)
        } else {
            Write-Output "SmbusIinFix loop was not running."
        }
    }

    "Restart" {
        if (-not (Test-Path $DaemonScript)) {
            throw "SmbusIinFix is not installed in $InstallDir. Run -Action Install first."
        }
        $oldProcs = @(Get-DaemonProcesses)
        if ($oldProcs.Count -gt 0) {
            $oldPids = ($oldProcs | ForEach-Object { $_.Id }) -join ", "
            Write-Output ("Stopping SmbusIinFix loop cleanly (PID={0})..." -f $oldPids)
        }
        Stop-DaemonCleanly
        $startRes = Start-DaemonAndVerify -TimeoutMs 10000
        if ($startRes.VerifiedReady) {
            Write-Output ("SmbusIinFix loop RESTARTED cleanly (PID={0}, startup diagnostic passed)." -f $startRes.Process.Id)
        } elseif ($startRes.Started) {
            Write-Output ("SmbusIinFix loop RESTARTING (PID={0}). Check $LogFile." -f $startRes.Process.Id)
        } else {
            Write-Output "WARNING: Daemon failed to restart cleanly. Check $LogFile."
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
        $vInfo    = Get-AcerNitroVariantInfo
        $guidance = Get-SmbusModelGuidance -Variant $vInfo.Variant

        $currentPoll    = $PollIntervalMs
        $currentStandby = 1500
        $allowUnsup     = $false
        $existingProf   = $guidance.RecommendedProfile
        if (Test-Path $ConfigPath) {
            try {
                $existingCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
                if ((-not $PSBoundParameters.ContainsKey("PollIntervalMs")) -and $existingCfg.PollIntervalMs) {
                    $currentPoll = [int]$existingCfg.PollIntervalMs
                }
                if ($existingCfg.StandbyIntervalMs -and [int]$existingCfg.StandbyIntervalMs -ge 500 -and [int]$existingCfg.StandbyIntervalMs -le 10000) {
                    $currentStandby = [int]$existingCfg.StandbyIntervalMs
                }
                if ($null -ne $existingCfg.AllowUnsupportedModel) {
                    $allowUnsup = [bool]$existingCfg.AllowUnsupportedModel
                }
                if ($existingCfg.Profile -and ($existingCfg.Profile -in $ProfileOrder)) {
                    $existingProf = [string]$existingCfg.Profile
                }
            } catch { }
        }

        $selectedProfile = $Profile
        if (($Interactive -or (-not $PSBoundParameters.ContainsKey("Profile"))) -and $IsInteractiveShell) {
            Show-ModelRecommendationBanner -VariantInfo $vInfo -Guidance $guidance
            $selectedProfile = Select-ProfileInteractive -VariantInfo $vInfo -Guidance $guidance -DefaultProfile $existingProf
        }

        $highPowerOverride = Assert-ProfileAllowedForModel -SelectedProfile $selectedProfile -Guidance $guidance -AllowOverride:$Force

        Write-ConfigFile -Prof $selectedProfile -PollMs $currentPoll -StandbyMs $currentStandby -AllowUnsupported:$allowUnsup -AllowHighPower:$highPowerOverride
        $pInfo = $ProfileMap[$selectedProfile]
        Write-Output ("Profile set to {0}: IIN_HOST={1} ({2} mA effective, {3})." -f $selectedProfile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts)
        Show-ProfileSafetyWarning -SelectedProfile $selectedProfile -Guidance $guidance

        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            Write-Output ("Running daemon (PID={0}) will hot-reload the new profile within ~2 seconds." -f $procs[0].Id)
        } else {
            Write-Output "Daemon is currently stopped. Run -Action Start to apply."
        }
    }

    "Status" {
        Write-Output "=== SmbusIinFix v$ScriptVersion Status ==="
        $vInfo    = Get-AcerNitroVariantInfo
        $guidance = Get-SmbusModelGuidance -Variant $vInfo.Variant
        Write-Output ("System      : Model='{0}', Variant='{1}', BIOS='{2}'" -f $vInfo.Model, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }), $vInfo.BiosVer)
        Write-Output ("Guidance    : {0} | Recommended={1}, ModelMax={2}" -f $guidance.Chassis, $guidance.RecommendedProfile, $guidance.MaxSafeProfile)
        Write-Output "Install Dir : $InstallDir (Exists=$(Test-Path $InstallDir))"
        if (Test-Path $TaskScript) {
            & $TaskScript -Action Status -InstallDir $InstallDir -TaskName $TaskName
        } else {
            Write-Output "Task        : NOT INSTALLED"
        }
        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            $pidList = ($procs | ForEach-Object { $_.Id }) -join ", "
            Write-Output ("Daemon Loop : RUNNING (PID={0})" -f $pidList)
        } else {
            Write-Output "Daemon Loop : STOPPED"
        }
        if (Test-Path $ConfigPath) {
            $c = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
            Write-Output ("Config      : Profile={0}, Target={1} ({2} mA effective), Poll={3}ms, Standby={4}ms" -f $c.Profile, $c.TargetWord, $c.EffectiveCurrentMa, $c.PollIntervalMs, $(if ($c.StandbyIntervalMs) { $c.StandbyIntervalMs } else { 1500 }))
        }
        if (Test-Path $DaemonScript) {
            Write-Output "--- Live Hardware Read ---"
            & $PsExe -NoProfile -ExecutionPolicy Bypass -File $DaemonScript -DiagnosticOnly
        }
        if (Test-Path $LogFile) {
            Write-Output "--- Last 5 Daemon Log Entries ---"
            Get-Content -Path $LogFile -Tail 5
        }
        Write-Output "Tip: Run -Action CheckUpstream to check if upstream Faxcon/acer-nitro-power-limit-unlock published a newer release."
    }

    "Diagnostic" {
        $scriptToRun = if (Test-Path $DaemonScript) { $DaemonScript } else { Join-Path $SourceDir "smbus_iin_daemon.ps1" }
        if (-not (Test-Path $scriptToRun)) { throw "smbus_iin_daemon.ps1 not found." }
        $diagArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptToRun, "-DiagnosticOnly")
        if ($Force) { $diagArgs += "-Force" }
        & $PsExe @diagArgs
    }

    "CheckUpstream" {
        Invoke-UpstreamReleaseCheck
    }

    "CheckUpdate" {
        Invoke-UpstreamReleaseCheck
    }
}
