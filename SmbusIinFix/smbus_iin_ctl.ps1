# smbus_iin_ctl.ps1
# Version: 0.4.6-fork (based on upstream v0.3.0)
# Master management CLI for SmbusIinFix (%ProgramData%\SmbusIinFix)
#
# Actions:
#   Install          - Verify variant & hardware, choose/apply profile & mode, harden ACLs, install & start daemon
#   Uninstall        - Stop loop, remove scheduled task (and any legacy updater tasks/URI), delete %ProgramData%\SmbusIinFix
#   Start            - Start the background loop and verify startup diagnostic passes
#   Stop             - Stop the background loop cleanly
#   Restart          - Cleanly stop, restart, and verify the background loop (ideal for wake/reload testing)
#   DisableAutoStart - Disable the auto-start scheduled task (boot/logon/wake)
#   EnableAutoStart  - Re-enable the auto-start scheduled task
#   SetProfile       - Switch power profile (interactive model-aware selector if -Profile omitted)
#   SetMode          - Switch engine mode: AlwaysOn (default, Dual-Pace 150ms/500ms + Thermal Guard) or Smart (0 EC idle)
#   Power            - Live real-time power monitor (APU/CPU, NVIDIA dGPU, Battery Drain/Charge, Est. Total DC W; no Admin, 0 EC traffic)
#   Watts            - Alias for Power
#   Monitor          - Alias for Power
#   Stats            - Show persistent cumulative daemon stats (MIN/AVG/MAX power, temps, Active vs Eco time, drain audit; no Admin)
#   Log              - Alias for Stats (shows stats + recent 1-minute CSV history)
#   History          - Alias for Stats -Tail 15 (shows stats + recent 1-minute CSV history)
#   ResetStats       - Zero cumulative session stats on the running daemon without restarting it (Admin)
#   ExportReport     - Export a sanitized diagnostic report (system, config, stats, ACPI events, recent log/CSV; no Admin)
#   Report           - Alias for ExportReport
#   Recommend        - Show detected laptop specs, safe wattage profiles, and adapter requirements (read-only)
#   Status           - Show daemon, task, active profile/mode, model guidance, and live hardware telemetry
#   Diagnostic       - Run read-only variant & hardware check without modifying anything
#   CheckUpstream    - Read-only check if upstream Faxcon/acer-nitro-power-limit-unlock has a newer release (never overwrites fork)
#   CheckUpdate      - Alias for CheckUpstream (read-only notice; never auto-overwrites fork)

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'Public CLI parameter -Profile preserved for backward compatibility with upstream v0.3.0.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Install", "Uninstall", "Start", "Stop", "Restart", "DisableAutoStart", "EnableAutoStart", "SetProfile", "SetMode", "Power", "Watts", "Monitor", "Stats", "Log", "History", "ResetStats", "ExportReport", "Report", "Recommend", "Status", "Diagnostic", "CheckUpstream", "CheckUpdate")]
    [string]$Action,

    [ValidateSet("150W", "160W", "170W", "180W")]
    [string]$Profile = "160W",

    [ValidateSet("Smart", "AlwaysOn")]
    [string]$Mode = "AlwaysOn",

    [ValidateRange(50, 2000)]
    [int]$PollIntervalMs = 150,

    [ValidateRange(150, 1000)]
    [int]$IdlePollIntervalMs = 500,

    [ValidateRange(3, 300)]
    [int]$CooldownSec = 5,

    [ValidateRange(250, 5000)]
    [int]$RefreshMs = 1000,

    [ValidateRange(0, 3600)]
    [int]$Samples = 0,

    [ValidateRange(0, 200)]
    [int]$Tail = 0,

    [string]$ReportPath = "",

    [switch]$ResetStats,
    [switch]$Force,
    [switch]$Interactive,
    [switch]$DisableUpdateCheck  # Deprecated no-op kept for CLI backward compatibility (auto-updater removed in fork)
)

$ErrorActionPreference = "Stop"
$ScriptVersion         = "0.4.6-fork"
$UpstreamBaseVersion   = "0.3.0"
$UpstreamRepo          = "Faxcon/acer-nitro-power-limit-unlock"

$InstallDir     = Join-Path $env:ProgramData "SmbusIinFix"
$TaskName       = "SmbusIinFix_Watchdog"
$SourceDir      = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$ConfigPath     = Join-Path $InstallDir "config.json"
$DaemonScript   = Join-Path $InstallDir "smbus_iin_daemon.ps1"
$TaskScript     = Join-Path $InstallDir "smbus_iin_task.ps1"
$PidFile        = Join-Path $InstallDir "smbus_iin_daemon.pid"
$StateFile      = Join-Path $InstallDir "daemon_state.json"
$StatsFile      = Join-Path $InstallDir "session_stats.json"
$HistoryCsvFile = Join-Path $InstallDir "telemetry_history.csv"
$ResetStatsFlag = Join-Path $InstallDir "reset_stats.flag"
$StopFlagFile   = Join-Path $InstallDir "stop.flag"
$LogFile        = Join-Path $InstallDir "smbus_iin_daemon.log"
$PsExe          = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"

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

$needsAdmin = ($Action -notin @("Recommend", "Power", "Watts", "Monitor", "Stats", "Log", "History", "ExportReport", "Report", "CheckUpstream", "CheckUpdate")) -or $ResetStats.IsPresent
if ($needsAdmin -and (-not (Test-IsAdministrator))) {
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
        [int]$IdlePollMs = 500,
        [int]$StandbyMs = 1500,
        [string]$RunMode = "AlwaysOn",
        [double]$WakeDcW = 102.0,
        [int]$IdleCooldown = 5,
        [bool]$PhaseLock = $true,
        [bool]$EventShield = $true,
        [bool]$AllowUnsupported = $false,
        [bool]$AllowHighPower = $false
    )
    $p = $ProfileMap[$Prof]
    $IdlePollMs = [Math]::Max($PollMs, $IdlePollMs)
    if ($PollMs -le 1000 -and $IdlePollMs -gt 1000) { $IdlePollMs = 1000 }
    $obj = [ordered]@{
        Profile                = $Prof
        TargetWord             = $p.WordHex
        EffectiveCurrentMa     = $p.EffectiveMa
        Mode                   = $RunMode
        PollIntervalMs         = $PollMs
        IdlePollIntervalMs     = $IdlePollMs
        StandbyIntervalMs      = $StandbyMs
        WakeDcWatts            = $WakeDcW
        IdleCooldownSec        = $IdleCooldown
        PhaseLockEnabled       = $PhaseLock
        EventShieldEnabled     = $EventShield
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

function Invoke-LivePowerMonitor {
    param([int]$IntervalMs = 1000, [int]$MaxSamples = 0)

    if (-not ("CtlPowerMonitorV2" -as [type])) {
        $monCs = @'
using System;
using System.Runtime.InteropServices;

public struct CtlPowerSample {
    public double ApuWatts;
    public double CpuPkgWatts;
    public double SocWatts;
    public double DgpuWatts;
    public int DgpuUtilPct;
    public int DgpuTempC;
    public bool DgpuAwake;
    public double CpuTempC;
    public bool HasCpuTemp;
    public string CpuTempSource;
    public double CpuPercent;
    public bool AcOnline;
    public bool BatteryCharging;
    public bool BatteryDischarging;
    public double BatteryRateWatts;
    public double DischargeWatts;
    public int BatteryPercent;
    public uint RemainingCapacityMwh;
    public uint MaxCapacityMwh;
    public double ChargeWatts;
    public double MeasuredWatts;
    public double EstimatedDcWatts;
    public bool HasEnergyMeter;
    public bool HasNvml;
}

public sealed class CtlPowerMonitorV2 : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_BATTERY_STATE {
        [MarshalAs(UnmanagedType.I1)] public bool AcOnLine;
        [MarshalAs(UnmanagedType.I1)] public bool BatteryPresent;
        [MarshalAs(UnmanagedType.I1)] public bool Charging;
        [MarshalAs(UnmanagedType.I1)] public bool Discharging;
        public byte Spare1;
        public byte Spare2;
        public byte Spare3;
        public byte Tag;
        public uint MaxCapacity;
        public uint RemainingCapacity;
        public int Rate;
        public uint EstimatedTime;
        public uint DefaultAlert1;
        public uint DefaultAlert2;
    }

    [DllImport("powrprof.dll", SetLastError = true)]
    private static extern uint CallNtPowerInformation(int InformationLevel, IntPtr lpInputBuffer, uint nInputBufferSize, out SYSTEM_BATTERY_STATE lpOutputBuffer, uint nOutputBufferSize);

    [StructLayout(LayoutKind.Sequential)]
    private struct FILETIME { public uint dwLowDateTime; public uint dwHighDateTime; }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemTimes(out FILETIME idleTime, out FILETIME kernelTime, out FILETIME userTime);

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhOpenQueryW(string szDataSource, IntPtr dwUserData, out IntPtr phQuery);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhAddEnglishCounterW(IntPtr hQuery, string szFullCounterPath, IntPtr dwUserData, out IntPtr phCounter);
    [DllImport("pdh.dll")]
    private static extern uint PdhCollectQueryData(IntPtr hQuery);
    [DllImport("pdh.dll")]
    private static extern uint PdhGetFormattedCounterValue(IntPtr hCounter, uint dwFormat, out uint lpdwType, out PDH_FMT_COUNTERVALUE pValue);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhGetFormattedCounterArrayW(IntPtr hCounter, uint dwFormat, ref uint lpdwBufferSize, ref uint lpdwItemCount, IntPtr ItemBuffer);
    [DllImport("pdh.dll")]
    private static extern uint PdhCloseQuery(IntPtr hQuery);

    [StructLayout(LayoutKind.Explicit)]
    private struct PDH_FMT_COUNTERVALUE {
        [FieldOffset(0)] public uint CStatus;
        [FieldOffset(8)] public double doubleValue;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct PDH_FMT_COUNTERVALUE_ITEM {
        public IntPtr szName;
        public PDH_FMT_COUNTERVALUE FmtValue;
    }
    private const uint PDH_FMT_DOUBLE = 0x00000200;

    [StructLayout(LayoutKind.Sequential)]
    private struct NvmlUtilization { public uint gpu; public uint memory; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryW(string lpFileName);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);
    [DllImport("kernel32.dll")]
    private static extern bool FreeLibrary(IntPtr hModule);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlInitDelegate();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlShutdownDelegate();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlGetHandleDelegate(uint index, out IntPtr device);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlGetPowerDelegate(IntPtr device, out uint powerMw);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlGetUtilDelegate(IntPtr device, out NvmlUtilization util);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int NvmlGetTempDelegate(IntPtr device, uint sensorType, out uint tempC);

    [StructLayout(LayoutKind.Sequential)]
    private struct DEVPROPKEY { public Guid fmtid; public uint pid; }

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_List_SizeW(out uint pulLen, string pszFilter, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_ListW(string pszFilter, char[] Buffer, uint BufferLen, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_DevNode_PropertyW(uint dnDevInst, ref DEVPROPKEY PropertyKey, out uint PropertyType, byte[] PropertyBuffer, ref uint PropertyBufferSize, uint ulFlags);

    private static DEVPROPKEY DEVPKEY_Device_PowerData = new DEVPROPKEY {
        fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"),
        pid = 32
    };

    private IntPtr _pdhQuery = IntPtr.Zero;
    private IntPtr _cntApu = IntPtr.Zero;
    private IntPtr _cntPkg = IntPtr.Zero;
    private IntPtr _cntTotal = IntPtr.Zero;
    private IntPtr _cntTzWild = IntPtr.Zero;
    private IntPtr _cntTz01 = IntPtr.Zero;
    private IntPtr _cntTz00 = IntPtr.Zero;
    private IntPtr _cntThrm = IntPtr.Zero;
    private IntPtr _tzArrBuf = IntPtr.Zero;
    private uint _tzArrCap = 0;
    private IntPtr _nvmlMod = IntPtr.Zero;
    private bool _nvmlInited = false;
    private bool _nvmlUnavailable = false;
    private IntPtr _nvmlDev = IntPtr.Zero;
    private NvmlShutdownDelegate _nvmlShutdown;
    private NvmlGetPowerDelegate _nvmlGetPower;
    private NvmlGetUtilDelegate _nvmlGetUtil;
    private NvmlGetTempDelegate _nvmlGetTemp;
    private uint _nvDevInst = 0;
    private bool _hasNvDevInst = false;
    private readonly byte[] _pnpBuf = new byte[128];
    private ulong _prevIdle = 0;
    private ulong _prevKernel = 0;
    private ulong _prevUser = 0;
    private bool _hasCpuBase = false;
    private double _cachedApuW = -1.0;
    private double _cachedPkgW = -1.0;
    private double _cachedTotalW = -1.0;
    private bool _hasValidEnergyReading = false;
    private int _zeroPdhStreak = 0;

    public CtlPowerMonitorV2() {
        InitPdh();
        FindNvidiaDevNode();
        InitNvmlIfAwake();
        SampleCpuPercent();
    }

    private void InitPdh() {
        try {
            IntPtr q;
            if (PdhOpenQueryW(null, IntPtr.Zero, out q) != 0) return;
            _pdhQuery = q;
            IntPtr c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(Apu Power)\Power", IntPtr.Zero, out c) == 0) _cntApu = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(RAPL_Package0_PKG)\Power", IntPtr.Zero, out c) == 0) _cntPkg = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(_Total)\Power", IntPtr.Zero, out c) == 0) _cntTotal = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(*)\Temperature", IntPtr.Zero, out c) == 0) _cntTzWild = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.TZ01)\Temperature", IntPtr.Zero, out c) == 0) _cntTz01 = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.TZ00)\Temperature", IntPtr.Zero, out c) == 0) _cntTz00 = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.THRM)\Temperature", IntPtr.Zero, out c) == 0) _cntThrm = c;
            if (_cntApu != IntPtr.Zero || _cntPkg != IntPtr.Zero || _cntTotal != IntPtr.Zero || _cntTzWild != IntPtr.Zero || _cntTz01 != IntPtr.Zero || _cntTz00 != IntPtr.Zero || _cntThrm != IntPtr.Zero) {
                PdhCollectQueryData(_pdhQuery);
            }
        } catch { }
    }

    private void FindNvidiaDevNode() {
        try {
            const string displayClass = "{4d36e968-e325-11ce-bfc1-08002be10318}";
            uint len;
            if (CM_Get_Device_ID_List_SizeW(out len, displayClass, 0x00000200) != 0 || len == 0) return;
            char[] buf = new char[len];
            if (CM_Get_Device_ID_ListW(displayClass, buf, len, 0x00000200) != 0) return;
            foreach (string id in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries)) {
                if (id.IndexOf("VEN_10DE", StringComparison.OrdinalIgnoreCase) >= 0) {
                    uint inst;
                    if (CM_Locate_DevNodeW(out inst, id, 0) == 0) {
                        _nvDevInst = inst;
                        _hasNvDevInst = true;
                        break;
                    }
                }
            }
        } catch { }
    }

    private int GetNvidiaPowerState() {
        if (!_hasNvDevInst) return -1;
        uint pType; uint sz = (uint)_pnpBuf.Length;
        if (CM_Get_DevNode_PropertyW(_nvDevInst, ref DEVPKEY_Device_PowerData, out pType, _pnpBuf, ref sz, 0) != 0 || sz < 8) return -1;
        return (int)BitConverter.ToUInt32(_pnpBuf, 4);
    }

    private void ShutdownNvml() {
        if (_nvmlInited && _nvmlShutdown != null) { try { _nvmlShutdown(); } catch { } }
        _nvmlInited = false; _nvmlDev = IntPtr.Zero;
    }

    private void InitNvmlIfAwake() {
        if (_nvmlInited || _nvmlUnavailable) return;
        if (_hasNvDevInst && GetNvidiaPowerState() > 1) return;
        try {
            if (_nvmlMod == IntPtr.Zero) {
                _nvmlMod = LoadLibraryW("nvml.dll");
                if (_nvmlMod == IntPtr.Zero) { _nvmlUnavailable = true; return; }
            }
            IntPtr pInit = GetProcAddress(_nvmlMod, "nvmlInit_v2");
            IntPtr pShut = GetProcAddress(_nvmlMod, "nvmlShutdown");
            IntPtr pHnd  = GetProcAddress(_nvmlMod, "nvmlDeviceGetHandleByIndex_v2");
            IntPtr pPwr  = GetProcAddress(_nvmlMod, "nvmlDeviceGetPowerUsage");
            IntPtr pUtil = GetProcAddress(_nvmlMod, "nvmlDeviceGetUtilizationRates");
            IntPtr pTemp = GetProcAddress(_nvmlMod, "nvmlDeviceGetTemperature");
            if (pInit == IntPtr.Zero || pHnd == IntPtr.Zero || pPwr == IntPtr.Zero) { _nvmlUnavailable = true; return; }
            var fnInit = (NvmlInitDelegate)Marshal.GetDelegateForFunctionPointer(pInit, typeof(NvmlInitDelegate));
            var fnHnd  = (NvmlGetHandleDelegate)Marshal.GetDelegateForFunctionPointer(pHnd, typeof(NvmlGetHandleDelegate));
            if (fnInit() != 0) return;
            IntPtr dev;
            if (fnHnd(0, out dev) != 0) {
                if (pShut != IntPtr.Zero) ((NvmlShutdownDelegate)Marshal.GetDelegateForFunctionPointer(pShut, typeof(NvmlShutdownDelegate)))();
                return;
            }
            _nvmlDev = dev;
            if (pShut != IntPtr.Zero) _nvmlShutdown = (NvmlShutdownDelegate)Marshal.GetDelegateForFunctionPointer(pShut, typeof(NvmlShutdownDelegate));
            _nvmlGetPower = (NvmlGetPowerDelegate)Marshal.GetDelegateForFunctionPointer(pPwr, typeof(NvmlGetPowerDelegate));
            if (pUtil != IntPtr.Zero) _nvmlGetUtil = (NvmlGetUtilDelegate)Marshal.GetDelegateForFunctionPointer(pUtil, typeof(NvmlGetUtilDelegate));
            if (pTemp != IntPtr.Zero) _nvmlGetTemp = (NvmlGetTempDelegate)Marshal.GetDelegateForFunctionPointer(pTemp, typeof(NvmlGetTempDelegate));
            _nvmlInited = true;
        } catch { }
    }

    private static ulong ToU64(FILETIME ft) { return ((ulong)ft.dwHighDateTime << 32) | ft.dwLowDateTime; }

    private double SampleCpuPercent() {
        FILETIME i, k, u;
        if (!GetSystemTimes(out i, out k, out u)) return 0.0;
        ulong idle = ToU64(i), kern = ToU64(k), user = ToU64(u);
        if (!_hasCpuBase) { _prevIdle = idle; _prevKernel = kern; _prevUser = user; _hasCpuBase = true; return 0.0; }
        ulong dIdle = idle - _prevIdle;
        ulong dTot  = (kern - _prevKernel) + (user - _prevUser);
        _prevIdle = idle; _prevKernel = kern; _prevUser = user;
        if (dTot == 0) return 0.0;
        return Math.Max(0.0, Math.Min(100.0, (double)(dTot - dIdle) * 100.0 / (double)dTot));
    }

    private double TryReadWildThermalC(out string zoneName) {
        zoneName = "";
        if (_cntTzWild == IntPtr.Zero) return -1.0;
        uint sz = _tzArrCap;
        uint cnt = 0;
        uint rc = PdhGetFormattedCounterArrayW(_cntTzWild, PDH_FMT_DOUBLE, ref sz, ref cnt, _tzArrBuf);
        if (rc == 0x800007D2 && sz > 0 && sz <= 65536) {
            if (_tzArrBuf != IntPtr.Zero) { Marshal.FreeHGlobal(_tzArrBuf); _tzArrBuf = IntPtr.Zero; _tzArrCap = 0; }
            _tzArrBuf = Marshal.AllocHGlobal((int)sz);
            _tzArrCap = sz;
            rc = PdhGetFormattedCounterArrayW(_cntTzWild, PDH_FMT_DOUBLE, ref sz, ref cnt, _tzArrBuf);
        }
        if (rc != 0 || cnt == 0 || _tzArrBuf == IntPtr.Zero) return -1.0;
        int itemSz = Marshal.SizeOf(typeof(PDH_FMT_COUNTERVALUE_ITEM));
        double bestC = -1.0;
        string bestZone = "";
        for (int i = 0; i < (int)cnt; i++) {
            PDH_FMT_COUNTERVALUE_ITEM it = (PDH_FMT_COUNTERVALUE_ITEM)Marshal.PtrToStructure(
                IntPtr.Add(_tzArrBuf, i * itemSz), typeof(PDH_FMT_COUNTERVALUE_ITEM));
            if (it.FmtValue.CStatus != 0 && it.FmtValue.CStatus != 1) continue;
            string nm = (it.szName != IntPtr.Zero) ? Marshal.PtrToStringUni(it.szName) : "";
            if (string.Equals(nm, "_Total", StringComparison.OrdinalIgnoreCase)) continue;
            double c = it.FmtValue.doubleValue - 273.15;
            if (c > 5.0 && c < 125.0 && c > bestC) {
                bestC = c;
                bestZone = nm ?? "";
            }
        }
        zoneName = bestZone;
        return bestC;
    }

    private double TryReadThermalC(IntPtr cnt) {
        if (cnt == IntPtr.Zero) return -1.0;
        uint t; PDH_FMT_COUNTERVALUE v;
        if (PdhGetFormattedCounterValue(cnt, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) {
            double c = v.doubleValue - 273.15;
            if (c > 5.0 && c < 130.0) return c;
        }
        return -1.0;
    }

    public CtlPowerSample Sample() {
        CtlPowerSample s = new CtlPowerSample();
        s.ApuWatts = -1.0; s.CpuPkgWatts = -1.0; s.CpuTempC = -1.0; s.BatteryPercent = -1;
        bool hasAnyEnergy = (_cntApu != IntPtr.Zero || _cntPkg != IntPtr.Zero || _cntTotal != IntPtr.Zero);
        bool hasAnyPdh    = hasAnyEnergy || _cntTzWild != IntPtr.Zero || _cntTz01 != IntPtr.Zero || _cntTz00 != IntPtr.Zero || _cntThrm != IntPtr.Zero;
        if (_pdhQuery != IntPtr.Zero && hasAnyPdh && PdhCollectQueryData(_pdhQuery) == 0) {
            uint t; PDH_FMT_COUNTERVALUE v;
            double rawApu = -1.0; double rawPkg = -1.0; double rawTot = -1.0;
            if (_cntApu != IntPtr.Zero && PdhGetFormattedCounterValue(_cntApu, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) rawApu = v.doubleValue / 1000.0;
            if (_cntPkg != IntPtr.Zero && PdhGetFormattedCounterValue(_cntPkg, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) rawPkg = v.doubleValue / 1000.0;
            if (_cntTotal != IntPtr.Zero && PdhGetFormattedCounterValue(_cntTotal, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) rawTot = v.doubleValue / 1000.0;
            if (rawApu > 0.05 || rawPkg > 0.05 || rawTot > 0.05) {
                if (rawApu >= 0.0) _cachedApuW = rawApu;
                if (rawPkg >= 0.0) _cachedPkgW = rawPkg;
                if (rawTot >= 0.0) _cachedTotalW = rawTot;
                _hasValidEnergyReading = true;
                _zeroPdhStreak = 0;
            } else if (hasAnyEnergy) {
                _zeroPdhStreak++;
                if (_zeroPdhStreak >= 3) {
                    if (rawApu >= 0.0) _cachedApuW = rawApu;
                    if (rawPkg >= 0.0) _cachedPkgW = rawPkg;
                    if (rawTot >= 0.0) _cachedTotalW = rawTot;
                }
            }
            string tzZone;
            double tc = TryReadWildThermalC(out tzZone);
            if (tc < 0.0) { tc = TryReadThermalC(_cntTz01); if (tc > 0.0) tzZone = @"\_TZ.TZ01"; }
            if (tc < 0.0) { tc = TryReadThermalC(_cntTz00); if (tc > 0.0) tzZone = @"\_TZ.TZ00"; }
            if (tc < 0.0) { tc = TryReadThermalC(_cntThrm); if (tc > 0.0) tzZone = @"\_TZ.THRM"; }
            if (tc > 0.0) { s.CpuTempC = tc; s.HasCpuTemp = true; s.CpuTempSource = tzZone; }
        }
        s.HasEnergyMeter = hasAnyEnergy && _hasValidEnergyReading && (_zeroPdhStreak < 20);
        s.ApuWatts = _cachedApuW;
        s.CpuPkgWatts = (_cachedPkgW >= 0.0) ? _cachedPkgW : _cachedTotalW;
        double maxCpuW = Math.Max(s.ApuWatts, s.CpuPkgWatts);
        s.SocWatts = (maxCpuW > 0.05) ? maxCpuW : ((_cachedTotalW > 0.05) ? _cachedTotalW : 0.0);

        int nvPs = GetNvidiaPowerState();
        if (nvPs > 1) {
            if (_nvmlInited) ShutdownNvml();
            s.DgpuAwake = false; s.DgpuWatts = 0.0;
        } else {
            s.DgpuAwake = (_hasNvDevInst && nvPs == 1) || _nvmlInited;
            if (!_nvmlInited && !_nvmlUnavailable) InitNvmlIfAwake();
            if (_nvmlInited) {
                uint mw;
                if (_nvmlGetPower(_nvmlDev, out mw) == 0) { s.DgpuWatts = mw / 1000.0; s.DgpuAwake = true; }
                else { ShutdownNvml(); }
                if (_nvmlInited && _nvmlGetUtil != null) { NvmlUtilization u; if (_nvmlGetUtil(_nvmlDev, out u) == 0) s.DgpuUtilPct = (int)u.gpu; }
                if (_nvmlInited && _nvmlGetTemp != null) { uint tc; if (_nvmlGetTemp(_nvmlDev, 0, out tc) == 0) s.DgpuTempC = (int)tc; }
            }
        }
        s.HasNvml = _nvmlInited;

        SYSTEM_BATTERY_STATE bs;
        if (CallNtPowerInformation(5, IntPtr.Zero, 0, out bs, (uint)Marshal.SizeOf(typeof(SYSTEM_BATTERY_STATE))) == 0) {
            s.AcOnline = bs.AcOnLine;
            bool rateKnown = (bs.Rate != unchecked((int)0x80000000));
            double rateW = rateKnown ? (bs.Rate / 1000.0) : 0.0;
            s.BatteryRateWatts = rateW;
            bool trulyCharging    = (rateKnown && rateW > 0.05) || (bs.Charging && (!rateKnown || rateW >= 0.0));
            bool trulyDischarging = (rateKnown && rateW < -0.05) || (bs.Discharging && !bs.Charging && (!rateKnown || rateW <= 0.0));
            s.BatteryCharging    = trulyCharging;
            s.BatteryDischarging = trulyDischarging;
            s.ChargeWatts        = (trulyCharging && rateW > 0.0) ? rateW : 0.0;
            s.DischargeWatts     = (trulyDischarging && rateW < 0.0) ? Math.Abs(rateW) : 0.0;
            s.RemainingCapacityMwh = bs.RemainingCapacity;
            s.MaxCapacityMwh       = bs.MaxCapacity;
            if (bs.MaxCapacity > 0) s.BatteryPercent = Math.Max(0, Math.Min(100, (int)Math.Round(((double)bs.RemainingCapacity * 100.0) / (double)bs.MaxCapacity)));
        }

        s.CpuPercent = SampleCpuPercent();
        s.MeasuredWatts = s.SocWatts + s.DgpuWatts + s.ChargeWatts;
        double extraLoadOverhead = (s.MeasuredWatts > 60.0) ? ((s.MeasuredWatts - 60.0) * 0.06) : 0.0;
        s.EstimatedDcWatts = s.MeasuredWatts + 15.0 + extraLoadOverhead;
        return s;
    }

    public void Dispose() {
        ShutdownNvml();
        if (_nvmlMod != IntPtr.Zero) { FreeLibrary(_nvmlMod); _nvmlMod = IntPtr.Zero; }
        if (_tzArrBuf != IntPtr.Zero) { Marshal.FreeHGlobal(_tzArrBuf); _tzArrBuf = IntPtr.Zero; _tzArrCap = 0; }
        if (_pdhQuery != IntPtr.Zero) { PdhCloseQuery(_pdhQuery); _pdhQuery = IntPtr.Zero; }
    }
}
'@
        Add-Type -TypeDefinition $monCs
    }

    $vInfo = Get-AcerNitroVariantInfo
    $cfgProfile = "160W"; $cfgMode = "AlwaysOn"; $targetWatts = 160; $wakeDc = 102.0; $cfgWordHex = "0x1000"; $cfgPollMs = 150; $cfgIdlePollMs = 500
    try {
        if (Test-Path -Path $ConfigPath -ErrorAction SilentlyContinue) {
            $c = Get-Content -Path $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($c.Profile)    { $cfgProfile = [string]$c.Profile }
            if ($c.TargetWord) { $cfgWordHex = [string]$c.TargetWord }
            if ($c.Mode)       { $cfgMode = [string]$c.Mode }
            if ($null -ne $c.PollIntervalMs)     { $cfgPollMs = [int]$c.PollIntervalMs }
            if ($null -ne $c.IdlePollIntervalMs) { $cfgIdlePollMs = [int]$c.IdlePollIntervalMs }
            if ($null -ne $c.WakeDcWatts)        { $wakeDc  = [double]$c.WakeDcWatts }
            if ($cfgProfile -match '^(\d+)W$') { $targetWatts = [int]$Matches[1] }
        }
    } catch { }
    $holdDc    = [Math]::Max(60.0,  $wakeDc - 12.0)

    $mon = New-Object CtlPowerMonitorV2
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $isInteractiveUi = $false
    try { $isInteractiveUi = ($MaxSamples -eq 0) -and (-not [Console]::IsOutputRedirected) } catch { }

    function New-StatBucket { return @{ Count = 0; Min = [double]::PositiveInfinity; Max = [double]::NegativeInfinity; Sum = 0.0 } }
    function Add-StatSample {
        param([hashtable]$Bucket, [double]$Value)
        $Bucket.Count++
        if ($Value -lt $Bucket.Min) { $Bucket.Min = $Value }
        if ($Value -gt $Bucket.Max) { $Bucket.Max = $Value }
        $Bucket.Sum += $Value
    }
    function Format-StatCols {
        param([hashtable]$Bucket, [double]$Curr, [string]$Unit, [bool]$Valid = $true)
        if (-not $Valid -and $Bucket.Count -eq 0) {
            return ("{0,8} {1,8} {2,8} {3,8}" -f "N/A", "N/A", "N/A", "N/A")
        }
        $cStr = if ($Valid) { [string]::Format($inv, "{0:F1} {1}", $Curr, $Unit) } else { "Sleep" }
        if ($Bucket.Count -gt 0) {
            $avg = $Bucket.Sum / $Bucket.Count
            $minStr = [string]::Format($inv, "{0:F1} {1}", $Bucket.Min, $Unit)
            $avgStr = [string]::Format($inv, "{0:F1} {1}", $avg, $Unit)
            $maxStr = [string]::Format($inv, "{0:F1} {1}", $Bucket.Max, $Unit)
        } else {
            $minStr = "N/A"; $avgStr = "N/A"; $maxStr = "N/A"
        }
        return ("{0,8} {1,8} {2,8} {3,8}" -f $cStr, $minStr, $avgStr, $maxStr)
    }

    function Write-UiLine {
        param([string]$Text, [string]$Color = "Gray", [int]$PadWidth = 82)
        if ($isInteractiveUi) {
            $outTxt = if ($Text.Length -gt $PadWidth) { $Text.Substring(0, $PadWidth) } elseif ($Text.Length -lt $PadWidth) { $Text.PadRight($PadWidth) } else { $Text }
            Write-Host $outTxt -ForegroundColor $Color
        } else {
            Write-Output $Text
        }
    }

    function Write-UiSegments {
        param([object[]]$Segments, [int]$PadWidth = 82)
        if ($isInteractiveUi) {
            $len = 0
            foreach ($seg in $Segments) {
                $t = [string]$seg[0]
                $c = [string]$seg[1]
                if ($len + $t.Length -gt $PadWidth) {
                    $take = [Math]::Max(0, $PadWidth - $len)
                    if ($take -gt 0) { Write-Host $t.Substring(0, $take) -ForegroundColor $c -NoNewline; $len += $take }
                    break
                }
                Write-Host $t -ForegroundColor $c -NoNewline
                $len += $t.Length
            }
            if ($len -lt $PadWidth) { Write-Host (" " * ($PadWidth - $len)) } else { Write-Host "" }
        } else {
            $sb = New-Object System.Text.StringBuilder
            foreach ($seg in $Segments) { [void]$sb.Append([string]$seg[0]) }
            Write-Output $sb.ToString()
        }
    }

    $sessionSw        = [System.Diagnostics.Stopwatch]::StartNew()
    $stApu            = New-StatBucket
    $stDgpu           = New-StatBucket
    $stSilicon        = New-StatBucket
    $stEstDc          = New-StatBucket
    $stGpuTemp        = New-StatBucket
    $stCpuTemp        = New-StatBucket
    $startBattPct     = -1
    $startBattPctAc   = -1
    $wasAcOnline      = $false
    $peakRemMwh       = [uint32]0
    $maxMwhDrop       = [uint32]0
    $everDrained      = $false
    $maxDrainW        = 0.0
    $maxChargeW       = 0.0
    $drainEventTicks  = 0
    $peakDrainContext = ""
    $prevSiliconW     = -1.0
    $prevChargeW      = -1.0
    $resetNoticeUntil = -1L
    $prevWinWidth     = -1
    $cursorHidden     = $false

    try {
        if ($isInteractiveUi) {
            try { [Console]::CursorVisible = $false; $cursorHidden = $true } catch { }
            Clear-Host
        }
        Start-Sleep -Milliseconds 350
        $iter = 0
        $exitRequested = $false

        while (-not $exitRequested) {
            $tickSw = [System.Diagnostics.Stopwatch]::StartNew()
            $iter++
            $s = $mon.Sample()

            # Guard against 1-3s stale ACPI _BST ChargeWatts during sudden GPU/CPU jumps (e.g. exiting loading screen):
            # TI BQ24780S DPM throttles charge current in microseconds, while Windows Battery Rate lags 1-3 seconds.
            $siliconW = $s.SocWatts + $s.DgpuWatts
            $effChargeW = $s.ChargeWatts
            $chargeStale = $false
            if ($prevSiliconW -ge 0.0 -and $s.ChargeWatts -gt 5.0 -and ([Math]::Abs($s.ChargeWatts - $prevChargeW) -lt 0.05) -and (($siliconW - $prevSiliconW) -ge 20.0)) {
                $chargeStale = $true
            }
            # Physically clamp stale/transient charge contribution to real headroom under active profile cap (accounting for 1.06x load factor)
            $silOverhead = 15.0 + $(if ($siliconW -gt 60.0) { ($siliconW - 60.0) * 0.06 } else { 0.0 })
            $silDcOnly   = $siliconW + $silOverhead
            if ($effChargeW -gt 0.5 -and (-not $s.BatteryDischarging)) {
                $headroomW = [Math]::Max(0.0, (([double]$targetWatts) - $silDcOnly) / 1.06)
                if ($chargeStale -or ($effChargeW -gt ($headroomW + 1.0))) {
                    $effChargeW = [Math]::Min($effChargeW, $headroomW)
                }
            }
            $prevSiliconW = $siliconW
            $prevChargeW  = $s.ChargeWatts

            $cleanMeasW = $siliconW + $effChargeW
            $cleanOver  = 15.0 + $(if ($cleanMeasW -gt 60.0) { ($cleanMeasW - 60.0) * 0.06 } else { 0.0 })
            $cleanEstDc = $cleanMeasW + $cleanOver

            if ($startBattPct -lt 0 -and $s.BatteryPercent -ge 0) { $startBattPct = $s.BatteryPercent }
            if ($s.AcOnline) {
                if (-not $wasAcOnline) {
                    # Just plugged into AC (or started on AC): baseline AC drain guard from current charge
                    $peakRemMwh     = $s.RemainingCapacityMwh
                    $startBattPctAc = $s.BatteryPercent
                }
                $wasAcOnline = $true
                if ($s.RemainingCapacityMwh -gt $peakRemMwh) { $peakRemMwh = $s.RemainingCapacityMwh }
                $curMwhDrop = if ($peakRemMwh -gt $s.RemainingCapacityMwh -and $s.RemainingCapacityMwh -gt 0) { [uint32]($peakRemMwh - $s.RemainingCapacityMwh) } else { [uint32]0 }
                if ($curMwhDrop -gt $maxMwhDrop) { $maxMwhDrop = $curMwhDrop }
            } else {
                $wasAcOnline = $false
            }
            if ($s.HasEnergyMeter -or $s.SocWatts -gt 0.05) { Add-StatSample -Bucket $stApu -Value $s.SocWatts }
            if ($s.HasNvml -or (-not $s.DgpuAwake))         { Add-StatSample -Bucket $stDgpu -Value $s.DgpuWatts }
            Add-StatSample -Bucket $stSilicon -Value $siliconW
            Add-StatSample -Bucket $stEstDc   -Value $cleanEstDc
            if ($s.HasNvml -and $s.DgpuAwake -and $s.DgpuTempC -gt 0) { Add-StatSample -Bucket $stGpuTemp -Value ([double]$s.DgpuTempC) }
            if ($s.HasCpuTemp -and $s.CpuTempC -gt 0.0)               { Add-StatSample -Bucket $stCpuTemp -Value $s.CpuTempC }

            # Query Daemon running status & live daemon_state.json
            $daemonTxt = "STOPPED"
            $daemonRunning = $false
            try {
                if (Test-IsAdministrator) {
                    $procs = @(Get-DaemonProcesses)
                    if ($procs.Count -gt 0) { $daemonTxt = "RUNNING (PID=$($procs[0].Id))"; $daemonRunning = $true }
                } else {
                    $existingMtx = $null
                    if ([System.Threading.Mutex]::TryOpenExisting("Global\SmbusIinFix_Daemon", [ref]$existingMtx)) {
                        $existingMtx.Dispose()
                        $daemonRunning = $true
                        $pidHint = ""
                        try {
                            if (Test-Path -Path $PidFile -ErrorAction SilentlyContinue) {
                                $rp = (Get-Content -Path $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
                                if ($rp -match '^\d+$') { $pidHint = "PID=$rp" }
                            }
                        } catch { }
                        $daemonTxt = if ($pidHint) { "RUNNING ($pidHint)" } else { "RUNNING (SYSTEM)" }
                    }
                }
            } catch { }

            $liveStateObj = $null
            if ($daemonRunning) {
                try {
                    if (Test-Path -Path $StateFile -ErrorAction SilentlyContinue) {
                        $liveStateObj = Get-Content -Path $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json
                        if ($liveStateObj.Profile -and ([string]$liveStateObj.Profile -ne $cfgProfile)) {
                            $cfgProfile = [string]$liveStateObj.Profile
                            if ($ProfileMap.ContainsKey($cfgProfile)) { $cfgWordHex = $ProfileMap[$cfgProfile].WordHex }
                            if ($cfgProfile -match '^(\d+)W$') { $targetWatts = [int]$Matches[1] }
                        }
                        if ($liveStateObj.Mode -and ([string]$liveStateObj.Mode -ne $cfgMode)) {
                            $cfgMode = [string]$liveStateObj.Mode
                        }
                    }
                } catch { }
            }

            $effDcNow = if ($s.HasEnergyMeter) { $cleanEstDc } else { ($s.CpuPercent * 0.80) + $s.DgpuWatts + $effChargeW + 15.0 }
            $needsBoost = ($s.BatteryDischarging -or ($s.DischargeWatts -ge 0.15) -or ($effDcNow -ge $wakeDc) -or ($s.DgpuAwake -and $s.HasNvml -and $s.DgpuWatts -ge 28.0 -and $effDcNow -ge 74.0) -or ($s.DgpuAwake -and $s.HasNvml -and $s.DgpuWatts -ge 18.0 -and $effDcNow -ge 92.0))

            $engineStateShort = "UNKNOWN"
            $engineColor = "Gray"
            $engineLine1 = ""
            $engineLine2 = ""
            if ($null -ne $liveStateObj -and $liveStateObj.State) {
                $engineStateShort = ([string]$liveStateObj.State).ToUpperInvariant()
                $pioStr = if ($liveStateObj.PawnIoOpen) { "PawnIO OPEN" } else { "PawnIO CLOSED" }
                $detStr = ([string]$liveStateObj.Detail) -replace '^Enforcing ', ''
                $pqStr  = if ($liveStateObj.State -eq "Active" -and $liveStateObj.PhaseQuietMs -gt 0) { " | Quiet: $($liveStateObj.PhaseQuietMs)ms" } else { "" }
                $engineLine1 = "{0} ({1} | {2}{3})" -f $engineStateShort, $detStr, $pioStr, $pqStr
                $engineLine2 = "Counters -> Wakes: {0} | Reapplies: {1} | Shield Pauses: {2}" -f $liveStateObj.SmartWakes, $liveStateObj.Reapplies, $liveStateObj.ShieldPauses
                switch ($engineStateShort) {
                    "ECOSTANDBY"  { $engineColor = "Green" }
                    "ACTIVE"      { $engineColor = "Yellow" }
                    "EVENTPAUSED" { $engineColor = "Magenta" }
                    "STANDBY"     { $engineColor = "DarkYellow" }
                    default       { $engineColor = "White" }
                }
            } else {
                if (-not $s.AcOnline) {
                    $engineStateShort = "STANDBY"; $engineColor = "DarkYellow"
                    $engineLine1 = "STANDBY (On Battery | PawnIO CLOSED)"
                } elseif ($cfgMode -eq "AlwaysOn") {
                    $engineStateShort = "ACTIVE"; $engineColor = "Yellow"
                    $engineLine1 = "ACTIVE (AlwaysOn -> Enforcing $cfgProfile)"
                } elseif ($needsBoost) {
                    $engineStateShort = "ACTIVE"; $engineColor = "Yellow"
                    $engineLine1 = "ACTIVE (Smart Wake -> Enforcing $cfgProfile)"
                } else {
                    $engineStateShort = "ECOSTANDBY"; $engineColor = "Green"
                    $engineLine1 = "ECO STANDBY (Idle / Light Load | PawnIO CLOSED)"
                }
                $engineLine2 = "Counters -> (start daemon to view live counters)"
            }

            # Track AC battery drain & charge records ONLY when AC is plugged in (on battery, laptop runs OEM stock!)
            if ($s.AcOnline) {
                if ($effChargeW -gt $maxChargeW) { $maxChargeW = $effChargeW }
                if ($s.BatteryDischarging -or $s.DischargeWatts -ge 0.05) {
                    $everDrained = $true
                    $drainEventTicks++
                    if ($s.DischargeWatts -ge $maxDrainW) {
                        $maxDrainW = $s.DischargeWatts
                        $peakDrainContext = [string]::Format($inv, "@ {0:F1}W DC ({1})", $cleanEstDc, $engineStateShort)
                    }
                }
                $mwhDrained = ($maxMwhDrop -ge 80) -or ($startBattPctAc -ge 0 -and $s.BatteryPercent -ge 0 -and $s.BatteryPercent -lt $startBattPctAc)
                if ($mwhDrained) { $everDrained = $true }
            }

            # Format session uptime (window session timer, NOT PC wall clock)
            $el = $sessionSw.Elapsed
            $sessionStr = "{0:00}:{1:00}:{2:00}" -f [int][Math]::Floor($el.TotalHours), $el.Minutes, $el.Seconds

            # Dynamic colors (on battery use calm OEM colors; never flash red overload/drain warnings when unplugged!)
            $dcColor = if (-not $s.AcOnline) { "Gray" } elseif ($silDcOnly -ge ($targetWatts - 5) -or $s.BatteryDischarging) { "Red" } elseif ($cleanEstDc -ge 127.0) { "Yellow" } elseif ($cleanEstDc -ge $wakeDc) { "Cyan" } else { "Green" }
            $gpuTempColor = if (-not $s.DgpuAwake -or $s.DgpuTempC -le 0) { "DarkGray" } elseif ($s.DgpuTempC -ge 85) { "Red" } elseif ($s.DgpuTempC -ge 72) { "Yellow" } else { "Green" }
            $cpuTempColor = if (-not $s.HasCpuTemp) { "DarkGray" } elseif ($s.CpuTempC -ge 90.0) { "Red" } elseif ($s.CpuTempC -ge 78.0) { "Yellow" } else { "Green" }

            $barMax = [Math]::Max(180.0, [double]$targetWatts)
            $barLen = 36
            $fill = [int][Math]::Round(([Math]::Min($cleanEstDc, $barMax) / $barMax) * $barLen)
            $barFill = "#" * $fill
            $barRest = "-" * ($barLen - $fill)

            $apuSub  = if ($s.CpuPkgWatts -ge 0) { [string]::Format($inv, "(Pkg {0:F1}W | Load {1,4:F1}%)", $s.CpuPkgWatts, $s.CpuPercent) } else { [string]::Format($inv, "(CPU Load {0,4:F1}%)", $s.CpuPercent) }
            $dgpuSub = if ($s.HasNvml -and $s.DgpuAwake) { [string]::Format($inv, "(Load {0,3}% | State D0)", $s.DgpuUtilPct) } elseif (-not $s.DgpuAwake) { "(Optimus D3 Sleep)" } else { "(NVML N/A)" }

            $battStateColor = "Green"
            $battRateTxt = "0.00W [Idle/Full]"
            if (-not $s.AcOnline) {
                $battStateColor = "Gray"
                $battRateTxt = if ($s.DischargeWatts -ge 0.05) { [string]::Format($inv, "-{0:F2}W [On Battery]", $s.DischargeWatts) } else { "0.00W [On Battery]" }
            } elseif ($s.BatteryDischarging -or $s.DischargeWatts -ge 0.05) {
                $battStateColor = "Red"
                $battRateTxt = [string]::Format($inv, "-{0:F2}W [DRAINING!]", $s.DischargeWatts)
            } elseif ($s.BatteryCharging -or $s.ChargeWatts -ge 0.05) {
                $battStateColor = "Cyan"
                $battRateTxt = [string]::Format($inv, "+{0:F2}W [Charging]", $s.ChargeWatts)
            }
            $battPctNow = if ($s.BatteryPercent -ge 0) { "$($s.BatteryPercent)%" } else { "N/A" }
            $battWhTxt = if ($s.MaxCapacityMwh -gt 0 -and $s.RemainingCapacityMwh -gt 0) {
                [string]::Format($inv, "{0:F1}/{1:F1}Wh", ($s.RemainingCapacityMwh / 1000.0), ($s.MaxCapacityMwh / 1000.0))
            } else { "" }
            $battDeltaTxt = if ($startBattPct -ge 0 -and $s.BatteryPercent -ge 0) {
                $dPct = $s.BatteryPercent - $startBattPct
                $sign = if ($dPct -gt 0) { "+" } else { "" }
                if ($battWhTxt) { "$battWhTxt, ${sign}${dPct}%" } else { "Start:$startBattPct%, ${sign}${dPct}%" }
            } else { "N/A" }
            $acStr = if ($s.AcOnline) { "AC Online" } else { "Battery" }

            # Flicker-free cursor reposition (adapts to wide or narrow terminals without clipping!)
            $padW = 92
            if ($isInteractiveUi) {
                try {
                    $curW = [Console]::WindowWidth
                    if ($curW -gt 40) { $padW = [Math]::Min(116, $curW - 1) }
                    if ($prevWinWidth -gt 0 -and $curW -ne $prevWinWidth) { Clear-Host }
                    $prevWinWidth = $curW
                    [Console]::SetCursorPosition(0, 0)
                } catch { Clear-Host }
            }

            $ruleW = [Math]::Min(82, $padW)
            $subRuleW = [Math]::Max(40, $ruleW - 2)
            $colHdr = "{0,8} {1,8} {2,8} {3,8}" -f "CURR", "MIN", "AVG", "MAX"

            Write-UiLine ("=" * $ruleW) "DarkCyan" $padW
            Write-UiSegments @(@("  SmbusIinFix v$ScriptVersion", "Cyan"), @("  |  ", "DarkGray"), @("Real-Time Power & Session Monitor", "White")) $padW
            Write-UiLine ("=" * $ruleW) "DarkCyan" $padW

            $varTag = if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }
            Write-UiSegments @(
                @("  Model   : ", "DarkGray"), @(("{0,-32}" -f "$($vInfo.Model) ($varTag)"), "White"),
                @("Session : ", "DarkGray"), @("$sessionStr", "Cyan")
            ) $padW
            Write-UiSegments @(
                @("  Daemon  : ", "DarkGray"), @(("{0,-32}" -f $daemonTxt), $(if ($daemonRunning) { "Green" } else { "Red" })),
                @("Profile : ", "DarkGray"), @("$cfgProfile ", "Yellow"), @("($cfgMode)", "White")
            ) $padW
            Write-UiSegments @(@("  Engine  : ", "DarkGray"), @($engineLine1, $engineColor)) $padW
            Write-UiSegments @(@("            ", "DarkGray"), @($engineLine2, "DarkGray")) $padW
            Write-UiLine "" "Gray" $padW

            Write-UiSegments @(@("  POWER MEASUREMENTS", "Cyan"), @(("{0,22}" -f ""), "Gray"), @($colHdr, "DarkCyan")) $padW
            Write-UiLine ("  " + ("-" * $subRuleW)) "DarkGray" $padW

            $apuCols  = (Format-StatCols -Bucket $stApu     -Curr $s.SocWatts   -Unit "W" -Valid ($s.HasEnergyMeter -or $s.SocWatts -gt 0.05))
            $dgpuCols = (Format-StatCols -Bucket $stDgpu    -Curr $s.DgpuWatts  -Unit "W" -Valid ($s.HasNvml -or (-not $s.DgpuAwake)))
            $silCols  = (Format-StatCols -Bucket $stSilicon -Curr $siliconW     -Unit "W" -Valid $true)
            $dcCols   = (Format-StatCols -Bucket $stEstDc   -Curr $cleanEstDc   -Unit "W" -Valid $true)

            Write-UiSegments @(@("  APU / CPU     ", "White"), @(("{0,-26}" -f $apuSub), "DarkGray"), @($apuCols, "White")) $padW
            Write-UiSegments @(@("  NVIDIA dGPU   ", "White"), @(("{0,-26}" -f $dgpuSub), "DarkGray"), @($dgpuCols, $(if ($s.DgpuWatts -ge 55.0) { "Yellow" } else { "White" }))) $padW
            Write-UiSegments @(@("  Silicon Total ", "Gray"),  @(("{0,-26}" -f "(APU + dGPU, live)"), "DarkGray"), @($silCols, "Gray")) $padW
            Write-UiSegments @(@("  Est. Total DC ", "Cyan"),  @(("{0,-26}" -f ([string]::Format($inv, "(Sys {0:F0}W + Chg {1:F0}W)", $silDcOnly, $effChargeW))), "DarkGray"), @($dcCols, $dcColor)) $padW
            Write-UiSegments @(
                @("  Load Bar      [", "DarkGray"), @($barFill, $dcColor), @($barRest, "DarkGray"), @("] ", "DarkGray"),
                @([string]::Format($inv, "{0,5:F1} / {1:F0} W", $cleanEstDc, $barMax), $dcColor)
            ) $padW
            Write-UiLine "" "Gray" $padW

            Write-UiSegments @(@("  TEMPERATURES", "Cyan"), @(("{0,28}" -f ""), "Gray"), @($colHdr, "DarkCyan")) $padW
            Write-UiLine ("  " + ("-" * $subRuleW)) "DarkGray" $padW

            $gpuTempCols = Format-StatCols -Bucket $stGpuTemp -Curr ([double]$s.DgpuTempC) -Unit "C" -Valid ($s.HasNvml -and $s.DgpuAwake -and $s.DgpuTempC -gt 0)
            $cpuTempCols = Format-StatCols -Bucket $stCpuTemp -Curr $s.CpuTempC            -Unit "C" -Valid ($s.HasCpuTemp -and $s.CpuTempC -gt 0)
            $cpuTzLbl = if ($s.CpuTempSource) { "(Thermal Zone $($s.CpuTempSource))" } else { "(ACPI Thermal Zone)" }
            if ($cpuTzLbl.Length -gt 25) { $cpuTzLbl = $cpuTzLbl.Substring(0, 24) + ")" }
            Write-UiSegments @(@("  NVIDIA dGPU   ", "White"), @(("{0,-26}" -f "(NVML Core Sensor)"), "DarkGray"), @($gpuTempCols, $gpuTempColor)) $padW
            Write-UiSegments @(@("  CPU / ACPI    ", "White"), @(("{0,-26}" -f $cpuTzLbl), "DarkGray"), @($cpuTempCols, $cpuTempColor)) $padW
            Write-UiLine "" "Gray" $padW

            Write-UiLine "  BATTERY & DRAIN GUARD" "Cyan" $padW
            Write-UiLine ("  " + ("-" * $subRuleW)) "DarkGray" $padW
            Write-UiSegments @(
                @("  Live Battery  : ", "DarkGray"), @($battRateTxt, $battStateColor),
                @(" | ", "DarkGray"), @($acStr, $(if ($s.AcOnline) { "Green" } else { "Yellow" })),
                @(" | ", "DarkGray"), @($battPctNow, "White"), @(" ($battDeltaTxt)", "DarkGray")
            ) $padW
            if ($everDrained) {
                if ($maxDrainW -ge 0.05) {
                    $drainTxt = [string]::Format($inv, "YES! Peak -{0:F2}W | -{1:F2}Wh | {2} ticks | {3}", $maxDrainW, ($maxMwhDrop / 1000.0), $drainEventTicks, $peakDrainContext)
                } elseif ($maxMwhDrop -gt 0) {
                    $elHrs = [Math]::Max(0.001, $sessionSw.Elapsed.TotalHours)
                    $avgMwhW = ($maxMwhDrop / 1000.0) / $elHrs
                    $drainTxt = [string]::Format($inv, "YES! Lost -{0} mWh (-{1:F2}Wh, ~{2:F1}W avg; OS rate lagged)", $maxMwhDrop, ($maxMwhDrop / 1000.0), $avgMwhW)
                } else {
                    $drainTxt = [string]::Format($inv, "YES! Battery % dropped on AC ({0}% -> {1}%; OS rate lagged)", $startBattPctAc, $s.BatteryPercent)
                }
                Write-UiSegments @(@("  Ever Drained? : ", "DarkGray"), @($drainTxt, "Red")) $padW
            } elseif (-not $s.AcOnline) {
                Write-UiSegments @(@("  Ever Drained? : ", "DarkGray"), @("On Battery (OEM Standby - AC Drain Guard paused)", "DarkGray")) $padW
            } else {
                $noDrainTxt = if ($maxMwhDrop -gt 0) {
                    [string]::Format($inv, "NO ({0} mWh jitter | 0.00W peak drain | Max Chg: +{1:F1}W)", $maxMwhDrop, $maxChargeW)
                } else {
                    [string]::Format($inv, "NO (0 mWh lost on AC | 0.00W peak drain | Max Chg: +{0:F1}W)", $maxChargeW)
                }
                Write-UiSegments @(@("  Ever Drained? : ", "DarkGray"), @($noDrainTxt, "Green")) $padW
            }
            Write-UiLine "" "Gray" $padW

            Write-UiLine "  LEGEND / STATIC REFERENCE" "DarkCyan" $padW
            Write-UiLine ("  " + ("-" * $subRuleW)) "DarkGray" $padW
            if ($cfgMode -eq "AlwaysOn") {
                Write-UiLine ([string]::Format($inv, "  Limits  : Cap {0} ({1}) | Dual-Pace: {2}ms Load / {3}ms Idle | Thermal >=80C", $cfgProfile, $cfgWordHex, $cfgPollMs, $cfgIdlePollMs)) "DarkGray" $padW
            } else {
                Write-UiLine ([string]::Format($inv, "  Limits  : Cap {0} ({1}) | Wake >={2:F0}W DC or dGPU>=28W&74W | Hold >={3:F0}W", $cfgProfile, $cfgWordHex, $wakeDc, $holdDc)) "DarkGray" $padW
            }
            Write-UiLine "  Power   : Stock EC ~127W | Est. DC = Silicon + Chg + 15W + 6% load (>60W)" "DarkGray" $padW
            Write-UiLine "  Monitor : Passive window (0 EC calls); Phase-Lock + Event Shield in daemon." "DarkGray" $padW
            Write-UiLine ("=" * $ruleW) "DarkCyan" $padW

            if ($isInteractiveUi) {
                $resetFlash = if ($resetNoticeUntil -gt $sessionSw.ElapsedMilliseconds) { "  [Stats reset!]" } else { "" }
                Write-UiSegments @(
                    @("  Controls: ", "DarkGray"), @("[R]", "Cyan"), @(" Reset Stats  |  ", "Gray"),
                    @("[Q]", "Cyan"), @("/", "DarkGray"), @("[Ctrl+C]", "Cyan"), @(" Exit  |  ", "Gray"),
                    @("Refresh: ${IntervalMs}ms", "DarkGray"), @($resetFlash, "Green")
                ) $padW
            }

            if ($MaxSamples -gt 0 -and $iter -ge $MaxSamples) { break }

            # Responsive wait loop (50 ms slices, compensating render time so 1 sample ~= exact RefreshMs)
            $didReset = $false
            while ($tickSw.ElapsedMilliseconds -lt $IntervalMs) {
                if ($isInteractiveUi) {
                    try {
                        while ([Console]::KeyAvailable) {
                            $k = [Console]::ReadKey($true)
                            if ($k.Key -eq [ConsoleKey]::R) {
                                $stApu     = New-StatBucket
                                $stDgpu    = New-StatBucket
                                $stSilicon = New-StatBucket
                                $stEstDc   = New-StatBucket
                                $stGpuTemp = New-StatBucket
                                $stCpuTemp = New-StatBucket
                                $startBattPct     = $s.BatteryPercent
                                $startBattPctAc   = if ($s.AcOnline) { $s.BatteryPercent } else { -1 }
                                $wasAcOnline      = [bool]$s.AcOnline
                                $peakRemMwh       = if ($s.AcOnline) { $s.RemainingCapacityMwh } else { [uint32]0 }
                                $maxMwhDrop       = [uint32]0
                                $everDrained      = $false
                                $maxDrainW        = 0.0
                                $maxChargeW       = 0.0
                                $drainEventTicks  = 0
                                $peakDrainContext = ""
                                $prevSiliconW     = -1.0
                                $prevChargeW      = -1.0
                                $sessionSw.Restart()
                                $resetNoticeUntil = $sessionSw.ElapsedMilliseconds + 2200L
                                $didReset = $true
                                Clear-Host
                                break
                            } elseif ($k.Key -eq [ConsoleKey]::Q -or $k.Key -eq [ConsoleKey]::Escape) {
                                $exitRequested = $true
                                break
                            }
                        }
                    } catch { }
                    if ($exitRequested -or $didReset) { break }
                }
                $remMs = $IntervalMs - [int]$tickSw.ElapsedMilliseconds
                if ($remMs -le 0) { break }
                Start-Sleep -Milliseconds ([Math]::Min(50, $remMs))
            }
        }
    } finally {
        if ($cursorHidden) { try { [Console]::CursorVisible = $true } catch { } }
        $mon.Dispose()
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
    if (Test-Path $StateFile)    { Remove-Item -Path $StateFile -Force -ErrorAction SilentlyContinue }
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
        $menuSrc = Join-Path $SourceDir "SmbusIinFix_Menu.cmd"
        if ((Test-Path $menuSrc) -and ($SourceDir -ne $InstallDir)) {
            Copy-Item -Path $menuSrc -Destination (Join-Path $InstallDir "SmbusIinFix_Menu.cmd") -Force
        }

        $blobSrc = Join-Path $SourceDir "LpcACPIEC.bin"
        $blobDst = Join-Path $InstallDir "LpcACPIEC.bin"
        if ((Test-Path $blobSrc) -and ($blobSrc -ne $blobDst)) {
            Copy-Item -Path $blobSrc -Destination $blobDst -Force
        }

        # Preserve custom settings on reinstall; preserve user Mode on v0.4.5+ configs unless -Mode was explicitly passed
        $standbyMs   = 1500
        $idlePollMs  = $IdlePollIntervalMs
        $runMode     = $Mode
        $wakeDc      = 102.0
        $coolSec     = $CooldownSec
        $phaseLock   = $true
        $eventShield = $true
        if (Test-Path $ConfigPath) {
            try {
                $oldCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
                if ($oldCfg.StandbyIntervalMs -and [int]$oldCfg.StandbyIntervalMs -ge 500 -and [int]$oldCfg.StandbyIntervalMs -le 10000) {
                    $standbyMs = [int]$oldCfg.StandbyIntervalMs
                }
                if ((-not $PSBoundParameters.ContainsKey("IdlePollIntervalMs")) -and $null -ne $oldCfg.IdlePollIntervalMs -and [int]$oldCfg.IdlePollIntervalMs -ge 150 -and [int]$oldCfg.IdlePollIntervalMs -le 1000) {
                    $idlePollMs = [int]$oldCfg.IdlePollIntervalMs
                }
                if ((-not $PSBoundParameters.ContainsKey("Mode")) -and $null -ne $oldCfg.IdlePollIntervalMs -and $oldCfg.Mode -in @("AlwaysOn", "Smart")) {
                    $runMode = [string]$oldCfg.Mode
                }
                if ($null -ne $oldCfg.WakeDcWatts) { $wakeDc = [double]$oldCfg.WakeDcWatts }
                if ((-not $PSBoundParameters.ContainsKey("CooldownSec")) -and ($null -ne $oldCfg.IdleCooldownSec) -and ([int]$oldCfg.IdleCooldownSec -ne 25)) {
                    $coolSec = [int]$oldCfg.IdleCooldownSec
                }
                if ($null -ne $oldCfg.PhaseLockEnabled)   { $phaseLock   = [bool]$oldCfg.PhaseLockEnabled }
                if ($null -ne $oldCfg.EventShieldEnabled) { $eventShield = [bool]$oldCfg.EventShieldEnabled }
            } catch { }
        }

        $idlePollMs = [Math]::Max($PollIntervalMs, $idlePollMs)
        if ($PollIntervalMs -le 1000 -and $idlePollMs -gt 1000) { $idlePollMs = 1000 }
        Write-ConfigFile -Prof $selectedProfile -PollMs $PollIntervalMs -IdlePollMs $idlePollMs -StandbyMs $standbyMs -RunMode $runMode -WakeDcW $wakeDc -IdleCooldown $coolSec -PhaseLock $phaseLock -EventShield $eventShield -AllowUnsupported:([bool]$Force) -AllowHighPower:$highPowerOverride
        Protect-InstallDirectoryAcl -Path $InstallDir

        $pInfo = $ProfileMap[$selectedProfile]
        Write-Output ("Configured profile: {0} ({1} -> {2} mA effective, {3}, mode={4}, loadPoll={5}ms, idlePoll={6}ms, phaseLock={7}, eventShield={8})" -f $selectedProfile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts, $runMode, $PollIntervalMs, $idlePollMs, $phaseLock, $eventShield)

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

        $currentPoll     = $PollIntervalMs
        $currentIdlePoll = $IdlePollIntervalMs
        $currentStandby  = 1500
        $currentMode     = $Mode
        $wakeDc          = 102.0
        $coolSec         = $CooldownSec
        $phaseLock       = $true
        $eventShield     = $true
        $allowUnsup      = $false
        $existingProf    = $guidance.RecommendedProfile
        if (Test-Path $ConfigPath) {
            try {
                $existingCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
                if ((-not $PSBoundParameters.ContainsKey("PollIntervalMs")) -and $existingCfg.PollIntervalMs) {
                    $currentPoll = [int]$existingCfg.PollIntervalMs
                }
                if ((-not $PSBoundParameters.ContainsKey("IdlePollIntervalMs")) -and $existingCfg.IdlePollIntervalMs) {
                    $currentIdlePoll = [int]$existingCfg.IdlePollIntervalMs
                }
                if ($existingCfg.StandbyIntervalMs -and [int]$existingCfg.StandbyIntervalMs -ge 500 -and [int]$existingCfg.StandbyIntervalMs -le 10000) {
                    $currentStandby = [int]$existingCfg.StandbyIntervalMs
                }
                if ((-not $PSBoundParameters.ContainsKey("Mode")) -and $existingCfg.Mode -and ($existingCfg.Mode -in @("Smart", "AlwaysOn"))) {
                    $currentMode = [string]$existingCfg.Mode
                }
                if ($null -ne $existingCfg.WakeDcWatts) { $wakeDc = [double]$existingCfg.WakeDcWatts }
                if ((-not $PSBoundParameters.ContainsKey("CooldownSec")) -and ($null -ne $existingCfg.IdleCooldownSec)) { $coolSec = [int]$existingCfg.IdleCooldownSec }
                if ($null -ne $existingCfg.PhaseLockEnabled)  { $phaseLock   = [bool]$existingCfg.PhaseLockEnabled }
                if ($null -ne $existingCfg.EventShieldEnabled){ $eventShield = [bool]$existingCfg.EventShieldEnabled }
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

        Write-ConfigFile -Prof $selectedProfile -PollMs $currentPoll -IdlePollMs $currentIdlePoll -StandbyMs $currentStandby -RunMode $currentMode -WakeDcW $wakeDc -IdleCooldown $coolSec -PhaseLock $phaseLock -EventShield $eventShield -AllowUnsupported:$allowUnsup -AllowHighPower:$highPowerOverride
        $pInfo = $ProfileMap[$selectedProfile]
        Write-Output ("Profile set to {0}: IIN_HOST={1} ({2} mA effective, {3}, Mode={4})." -f $selectedProfile, $pInfo.WordHex, $pInfo.EffectiveMa, $pInfo.ApproxWatts, $currentMode)
        Show-ProfileSafetyWarning -SelectedProfile $selectedProfile -Guidance $guidance

        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            Write-Output ("Running daemon (PID={0}) will hot-reload the new profile within ~2 seconds." -f $procs[0].Id)
        } else {
            Write-Output "Daemon is currently stopped. Run -Action Start to apply."
        }
    }

    "SetMode" {
        if (-not (Test-Path $ConfigPath)) { throw "SmbusIinFix is not installed in $InstallDir." }
        $existingCfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
        $prof     = if ($existingCfg.Profile -and ($existingCfg.Profile -in $ProfileOrder)) { [string]$existingCfg.Profile } else { "160W" }
        $targetMode = if ($PSBoundParameters.ContainsKey("Mode")) { $Mode } elseif ($existingCfg.Mode -and ($existingCfg.Mode -in @("Smart", "AlwaysOn"))) { [string]$existingCfg.Mode } else { "AlwaysOn" }
        $poll     = if ($existingCfg.PollIntervalMs) { [int]$existingCfg.PollIntervalMs } else { 150 }
        $idlePoll = if ($PSBoundParameters.ContainsKey("IdlePollIntervalMs")) { $IdlePollIntervalMs } elseif ($existingCfg.IdlePollIntervalMs) { [int]$existingCfg.IdlePollIntervalMs } else { 500 }
        $standby  = if ($existingCfg.StandbyIntervalMs) { [int]$existingCfg.StandbyIntervalMs } else { 1500 }
        $wakeDc   = if ($null -ne $existingCfg.WakeDcWatts) { [double]$existingCfg.WakeDcWatts } else { 102.0 }
        $coolSec  = if ($PSBoundParameters.ContainsKey("CooldownSec")) { $CooldownSec } elseif ($null -ne $existingCfg.IdleCooldownSec) { [int]$existingCfg.IdleCooldownSec } else { 5 }
        $pLock    = if ($null -ne $existingCfg.PhaseLockEnabled) { [bool]$existingCfg.PhaseLockEnabled } else { $true }
        $eShield  = if ($null -ne $existingCfg.EventShieldEnabled) { [bool]$existingCfg.EventShieldEnabled } else { $true }
        $allowU   = if ($null -ne $existingCfg.AllowUnsupportedModel) { [bool]$existingCfg.AllowUnsupportedModel } else { $false }
        $allowH   = if ($null -ne $existingCfg.AllowHighPowerOverride) { [bool]$existingCfg.AllowHighPowerOverride } else { $false }

        $idlePoll = [Math]::Max($poll, $idlePoll)
        if ($poll -le 1000 -and $idlePoll -gt 1000) { $idlePoll = 1000 }
        Write-ConfigFile -Prof $prof -PollMs $poll -IdlePollMs $idlePoll -StandbyMs $standby -RunMode $targetMode -WakeDcW $wakeDc -IdleCooldown $coolSec -PhaseLock $pLock -EventShield $eShield -AllowUnsupported:$allowU -AllowHighPower:$allowH
        if ($targetMode -eq "Smart") {
            Write-Output ("Mode set to SMART (Cooldown={0}s, EventShield={1}): 0 EC/PawnIO traffic at idle/browser, instant wake on >=112W/drain/-40mWh or dGPU>=28W&74W (0.00 W drain)." -f $coolSec, $eShield)
        } else {
            Write-Output ("Mode set to ALWAYSON (Dual-Pace {0}ms Load / {1}ms Idle, Thermal Guard >=80C, EventShield={2}): Always-armed on barrel AC with ~90% less EC traffic than v0.3.0." -f $poll, $idlePoll, $eShield)
        }
        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            Write-Output ("Running daemon (PID={0}) will hot-reload the new mode within ~2 seconds." -f $procs[0].Id)
        }
    }

    { $_ -in @("Power", "Watts", "Monitor") } {
        Invoke-LivePowerMonitor -IntervalMs $RefreshMs -MaxSamples $Samples
    }

    "ResetStats" {
        if (-not (Test-Path $InstallDir)) { throw "SmbusIinFix is not installed in $InstallDir." }
        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -gt 0) {
            Set-Content -Path $ResetStatsFlag -Value "reset" -Encoding ASCII -Force
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 3000 -and (Test-Path $ResetStatsFlag)) { Start-Sleep -Milliseconds 150 }
            Write-Output ("Cumulative daemon stats reset cleanly (daemon PID={0} stayed running)." -f $procs[0].Id)
        } else {
            if (Test-Path $StatsFile) { Remove-Item -Path $StatsFile -Force -ErrorAction SilentlyContinue }
            Write-Output "Daemon is stopped; cleared saved session_stats.json."
        }
    }

    { $_ -in @("Stats", "Log", "History") } {
        if ($ResetStats) {
            if (-not (Test-Path $InstallDir)) { throw "SmbusIinFix is not installed in $InstallDir." }
            $procs = @(Get-DaemonProcesses)
            if ($procs.Count -gt 0) {
                Set-Content -Path $ResetStatsFlag -Value "reset" -Encoding ASCII -Force
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                while ($sw.ElapsedMilliseconds -lt 3000 -and (Test-Path $ResetStatsFlag)) { Start-Sleep -Milliseconds 150 }
                Write-Output ("Cumulative daemon stats reset cleanly (daemon PID={0})." -f $procs[0].Id)
            } else {
                if (Test-Path $StatsFile) { Remove-Item -Path $StatsFile -Force -ErrorAction SilentlyContinue }
                Write-Output "Daemon is stopped; cleared saved session_stats.json."
                break
            }
        }

        if (-not (Test-Path $StatsFile)) {
            Write-Output "No persistent stats found at: $StatsFile"
            Write-Output "Install/restart SmbusIinFix v$ScriptVersion first so the daemon creates session_stats.json."
            break
        }

        $st = Get-Content -Path $StatsFile -Raw -ErrorAction Stop | ConvertFrom-Json
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $useColor = $false
        try { $useColor = -not [Console]::IsOutputRedirected } catch { }

        function Write-StatLine {
            param([string]$Txt, [string]$Col = "Gray")
            if ($useColor) { Write-Host $Txt -ForegroundColor $Col } else { Write-Output $Txt }
        }
        function Write-StatSegs {
            param([object[]]$Segs)
            if ($useColor) {
                foreach ($sg in $Segs) { Write-Host ([string]$sg[0]) -ForegroundColor ([string]$sg[1]) -NoNewline }
                Write-Host ""
            } else {
                $sb = New-Object System.Text.StringBuilder
                foreach ($sg in $Segs) { [void]$sb.Append([string]$sg[0]) }
                Write-Output $sb.ToString()
            }
        }
        function Format-Dur {
            param([double]$Sec)
            $ts = [TimeSpan]::FromSeconds([Math]::Max(0.0, $Sec))
            return ("{0:00}:{1:00}:{2:00}" -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
        }
        function Format-StatTriple {
            param($AllB, $ActB, [string]$Unit)
            $a1 = if ($null -ne $AllB -and $AllB.Samples -gt 0 -and $null -ne $AllB.Avg) { [string]::Format($inv, "{0:F1} {1}", [double]$AllB.Avg, $Unit) } else { "N/A" }
            $a2 = if ($null -ne $ActB -and $ActB.Samples -gt 0 -and $null -ne $ActB.Avg) { [string]::Format($inv, "{0:F1} {1}", [double]$ActB.Avg, $Unit) } else { "N/A" }
            $mx = if ($null -ne $AllB -and $AllB.Samples -gt 0 -and $null -ne $AllB.Max) { [string]::Format($inv, "{0:F1} {1}", [double]$AllB.Max, $Unit) } else { "N/A" }
            return ("{0,10} {1,10} {2,10}" -f $a1, $a2, $mx)
        }
        function Format-TempTriple {
            param($B)
            if ($null -eq $B -or $B.Samples -le 0 -or $null -eq $B.Avg) { return ("{0,10} {1,10} {2,10}" -f "N/A", "N/A", "N/A") }
            return ("{0,10} {1,10} {2,10}" -f ([string]::Format($inv, "{0:F1} C", [double]$B.Min)), ([string]::Format($inv, "{0:F1} C", [double]$B.Avg)), ([string]::Format($inv, "{0:F1} C", [double]$B.Max)))
        }

        $totS = [Math]::Max(1.0, [double]$st.UptimeSec)
        $actPct = [Math]::Round(([double]$st.TimeActiveSec * 100.0) / $totS, 1)
        $ecoPct = [Math]::Round(([double]$st.TimeEcoStandbySec * 100.0) / $totS, 1)
        $pauPct = [Math]::Round(([double]$st.TimeEventPausedSec * 100.0) / $totS, 1)

        $rule = "=" * 82
        $sub  = "  " + ("-" * 80)
        Write-StatLine $rule "DarkCyan"
        Write-StatSegs @(@("  SmbusIinFix v$($st.Version)", "Cyan"), @("  |  ", "DarkGray"), @("Persistent Session Stats & Drain Audit", "White"))
        Write-StatLine $rule "DarkCyan"
        Write-StatSegs @(@("  Model   : ", "DarkGray"), @(("{0,-31}" -f "$($st.Model) ($($st.Variant))"), "White"), @("Profile : ", "DarkGray"), @("$($st.Profile) ($($st.TargetWord)) ", "Yellow"), @("[$($st.Mode)]", "White"))
        Write-StatSegs @(@("  Started : ", "DarkGray"), @(("{0,-31}" -f $st.StartedLocal), "Cyan"), @("Uptime  : ", "DarkGray"), @((Format-Dur $st.UptimeSec), "White"), @("  (Updated: $($st.LastUpdatedLocal.Substring(11)))", "DarkGray"))
        Write-StatSegs @(@("  State   : ", "DarkGray"), @("$($st.CurrentState) ($($st.CurrentDetail))", $(if ($st.CurrentState -eq "Active") { "Yellow" } elseif ($st.CurrentState -eq "EcoStandby") { "Green" } else { "Gray" })))
        if ($st.Mode -eq "AlwaysOn" -and ($null -ne $st.PSObject.Properties["TimeActiveLoadSec"]) -and ($null -ne $st.PSObject.Properties["TimeActiveIdleSec"])) {
            $ldPct = [Math]::Round(([double]$st.TimeActiveLoadSec * 100.0) / $totS, 1)
            $idPct = [Math]::Round(([double]$st.TimeActiveIdleSec * 100.0) / $totS, 1)
            Write-StatSegs @(
                @("  Time    : ", "DarkGray"),
                @([string]::Format($inv, "Active {0} (Load {1:F1}% / Idle {2:F1}%)", (Format-Dur $st.TimeActiveSec), $ldPct, $idPct), "Yellow"), @(" | ", "DarkGray"),
                @([string]::Format($inv, "Paused {0:F0}s ({1:F1}%)", [double]$st.TimeEventPausedSec, $pauPct), "Magenta")
            )
        } else {
            Write-StatSegs @(
                @("  Time    : ", "DarkGray"),
                @([string]::Format($inv, "Active {0} ({1:F1}%)", (Format-Dur $st.TimeActiveSec), $actPct), "Yellow"), @(" | ", "DarkGray"),
                @([string]::Format($inv, "Eco 0-EC {0} ({1:F1}%)", (Format-Dur $st.TimeEcoStandbySec), $ecoPct), "Green"), @(" | ", "DarkGray"),
                @([string]::Format($inv, "Paused {0:F0}s ({1:F1}%)", [double]$st.TimeEventPausedSec, $pauPct), "Magenta")
            )
        }
        Write-StatLine ""
        $actColHdr = if ($st.Mode -eq "AlwaysOn") { "LOAD AVG" } else { "ACTIVE AVG" }
        Write-StatSegs @(@("  POWER STATS (SINCE APPLIED)", "Cyan"), @(("{0,20}" -f ""), "Gray"), @(("{0,10} {1,10} {2,10}" -f "ALL AVG", $actColHdr, "MAX"), "DarkCyan"))
        Write-StatLine $sub "DarkGray"
        Write-StatSegs @(@("  APU / CPU      ", "White"), @(("{0,-32}" -f "(AMD/Intel Energy Meter)"), "DarkGray"), @((Format-StatTriple $st.PowerOverall.ApuW $st.PowerActive.ApuW "W"), "White"))
        Write-StatSegs @(@("  NVIDIA dGPU    ", "White"), @(("{0,-32}" -f "(NVML D0-Only Sensor)"), "DarkGray"), @((Format-StatTriple $st.PowerOverall.DgpuW $st.PowerActive.DgpuW "W"), "Yellow"))
        Write-StatSegs @(@("  Silicon Total  ", "Gray"),  @(("{0,-32}" -f "(APU + dGPU combined)"), "DarkGray"), @((Format-StatTriple $st.PowerOverall.SiliconW $st.PowerActive.SiliconW "W"), "Gray"))
        Write-StatSegs @(@("  Sys DC (NoChg) ", "Cyan"),  @(("{0,-32}" -f "(Silicon + VRM/platform)"), "DarkGray"), @((Format-StatTriple $st.PowerOverall.SysDcW $st.PowerActive.SysDcW "W"), "Cyan"))
        Write-StatSegs @(@("  Est. Total DC  ", "Cyan"),  @(("{0,-32}" -f "(Sys DC + clamped Charge)"), "DarkGray"), @((Format-StatTriple $st.PowerOverall.EstDcW $st.PowerActive.EstDcW "W"), "White"))
        if ($st.PeakSiliconDetail) {
            $pkTime = if ($st.PeakSiliconLocal -and $st.PeakSiliconLocal.Length -ge 19) { $st.PeakSiliconLocal.Substring(11, 8) } else { [string]$st.PeakSiliconLocal }
            Write-StatSegs @(@("  Peak Silicon   : ", "DarkGray"), @("$($st.PeakSiliconDetail)", "White"), @(" @ $pkTime", "DarkGray"))
        }
        Write-StatLine ""
        Write-StatSegs @(@("  TEMPERATURES", "Cyan"), @(("{0,35}" -f ""), "Gray"), @(("{0,10} {1,10} {2,10}" -f "MIN", "AVG", "MAX"), "DarkCyan"))
        Write-StatLine $sub "DarkGray"
        $gMax = if ($null -ne $st.Temperatures.GpuTempC.Max) { [double]$st.Temperatures.GpuTempC.Max } else { 0.0 }
        $cMax = if ($null -ne $st.Temperatures.CpuTempC.Max) { [double]$st.Temperatures.CpuTempC.Max } else { 0.0 }
        Write-StatSegs @(@("  NVIDIA dGPU    ", "White"), @(("{0,-32}" -f "(NVML Core Sensor)"), "DarkGray"), @((Format-TempTriple $st.Temperatures.GpuTempC), $(if ($gMax -ge 85) { "Red" } elseif ($gMax -ge 75) { "Yellow" } else { "Green" })))
        Write-StatSegs @(@("  CPU / ACPI     ", "White"), @(("{0,-32}" -f "(ACPI Thermal Zone)"), "DarkGray"), @((Format-TempTriple $st.Temperatures.CpuTempC), $(if ($cMax -ge 90) { "Red" } elseif ($cMax -ge 78) { "Yellow" } else { "Green" })))
        Write-StatLine ""
        Write-StatLine "  BATTERY & TRUE mWh DRAIN AUDIT (AC ONLINE)" "Cyan"
        Write-StatLine $sub "DarkGray"
        $b = $st.Battery
        $curWh = if ($b.MaxCapMwh -gt 0) { [string]::Format($inv, "{0:F1}/{1:F1}Wh", ($b.CurRemMwh / 1000.0), ($b.MaxCapMwh / 1000.0)) } else { "N/A" }
        $minAcTxt = if ($b.MinPctAc -ge 0) { "$($b.MinPctAc)%" } else { "N/A" }
        Write-StatSegs @(
            @("  Battery Range  : ", "DarkGray"),
            @("Start $($b.StartPct)% | Min(AC) $minAcTxt | Now $($b.CurPct)% ($curWh)", "White"),
            @([string]::Format($inv, " | MaxChg +{0:F1}W", [double]$b.MaxChargeW), "Cyan")
        )
        if ($b.EverDrainedAc) {
            Write-StatSegs @(
                @("  Ever Drained?  : ", "DarkGray"),
                @([string]::Format($inv, "YES! Max Drop -{0} mWh (-{1:F2}Wh) | Peak -{2:F2}W | {3} events", $b.MaxMwhDropAc, ($b.MaxMwhDropAc / 1000.0), [double]$b.PeakDrainW, $b.DrainEvents), "Red")
            )
            $dLog = @($b.DrainLog | Where-Object { $null -ne $_ })
            if ($dLog.Count -gt 0) {
                Write-StatLine "  Recent AC Drain Events:" "Yellow"
                foreach ($ev in $dLog) {
                    $tStr = if ($ev.AtLocal -and $ev.AtLocal.Length -ge 19) { $ev.AtLocal.Substring(11, 8) } else { [string]$ev.AtLocal }
                    $rsn = ([string]$ev.Reason) -replace '^Rate ', '' -replace ' / ', '/'
                    if ($rsn.Length -gt 14) { $rsn = $rsn.Substring(0, 14) }
                    $stTxt = [string]$ev.State
                    if ($stTxt.Length -gt 24) { $stTxt = $stTxt.Substring(0, 24) }
                    Write-StatLine ([string]::Format($inv, "  {0} | {1,-14} | {2,3}% | {3,3:F0}W(G{4:F0}) | {5,2}C | {6}", $tStr, $rsn, $ev.BattPct, [double]$ev.EstDcW, [double]$ev.DgpuW, $ev.GpuTempC, $stTxt)) "Red"
                }
            }
        } else {
            Write-StatSegs @(
                @("  Ever Drained?  : ", "DarkGray"),
                @("NO (0 mWh lost on AC | 0.00W peak drain | 0 drain events)", "Green")
            )
        }
        Write-StatLine ""
        Write-StatLine "  ENGINE HEALTH & COUNTERS" "DarkCyan"
        Write-StatLine $sub "DarkGray"
        $cn = $st.Counters
        Write-StatLine ("  Smart Wakes: {0} | EC Reapplies: {1} (PhaseQuiet: {2}ms) | Shield Pauses: {3}" -f $cn.SmartWakes, $cn.Reapplies, $cn.PhaseQuietMs, $cn.ShieldPauses) "Gray"
        Write-StatLine ("  Recovered Glitches: {0} | Write Verify Retries: {1}" -f $cn.RecoveredGlitches, $cn.WriteVerifyRetries) "DarkGray"
        Write-StatLine ("  Stats : {0}" -f $StatsFile) "DarkGray"
        Write-StatLine ("  CSV   : {0}" -f $HistoryCsvFile) "DarkGray"
        Write-StatLine $rule "DarkCyan"

        $showTail = $Tail
        if ($showTail -eq 0 -and ($Action -in @("Log", "History"))) { $showTail = 15 }
        if ($showTail -gt 0) {
            if (Test-Path $HistoryCsvFile) {
                $rows = @(Import-Csv -Path $HistoryCsvFile | Select-Object -Last $showTail)
                if ($rows.Count -gt 0) {
                    Write-StatLine ""
                    Write-StatLine ("  1-MINUTE ROLLING TELEMETRY HISTORY (Last {0} min, Watts / C)" -f $rows.Count) "Cyan"
                    Write-StatLine $sub "DarkGray"
                    Write-StatLine ("  {0,-8} {1,-9} {2,5} {3,5} {4,6} {5,6} {6,4} {7,4} {8,4} {9,6} {10,5}" -f "TIME", "STATE", "APU", "dGPU", "DCAVG", "DCMAX", "GPUC", "CPUC", "BATT", "mWh", "DROP") "DarkCyan"
                    foreach ($r in $rows) {
                        $tm = if ($r.Timestamp -and $r.Timestamp.Length -ge 19) { $r.Timestamp.Substring(11, 8) } else { [string]$r.Timestamp }
                        $stShort = if ($r.State.Length -gt 9) { $r.State.Substring(0, 9) } else { $r.State }
                        $col = if ([int]$r.MwhDropAc -ge 80) { "Red" } elseif ($r.State -eq "Active") { "Yellow" } else { "Gray" }
                        Write-StatLine ("  {0,-8} {1,-9} {2,5} {3,5} {4,6} {5,6} {6,4} {7,4} {8,3}% {9,6} {10,5}" -f $tm, $stShort, $r.ApuAvgW, $r.DgpuAvgW, $r.EstDcAvgW, $r.EstDcMaxW, $r.GpuMaxC, $r.CpuMaxC, $r.BattPct, $r.RemMwh, $r.MwhDropAc) $col
                    }
                    Write-StatLine $rule "DarkCyan"
                }
            } else {
                Write-StatLine "  (1-minute CSV history will appear after the first 60 seconds of uptime.)" "DarkGray"
            }
        } else {
            Write-StatLine "  Tip: -Action Stats -Tail 15 (or -Action History) | -Action ResetStats to zero" "DarkGray"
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
            $cMode     = if ($c.Mode) { [string]$c.Mode } else { "AlwaysOn" }
            $cPl       = if ($null -ne $c.PhaseLockEnabled) { [bool]$c.PhaseLockEnabled } else { $true }
            $cShield   = if ($null -ne $c.EventShieldEnabled) { [bool]$c.EventShieldEnabled } else { $true }
            $cCool     = if ($null -ne $c.IdleCooldownSec) { [int]$c.IdleCooldownSec } else { 5 }
            $cWakeDc   = if ($null -ne $c.WakeDcWatts) { [double]$c.WakeDcWatts } else { 102.0 }
            $cIdlePoll = if ($null -ne $c.IdlePollIntervalMs) { [int]$c.IdlePollIntervalMs } else { 500 }
            Write-Output ("Config      : Profile={0}, Target={1} ({2} mA effective), Mode={3}, LoadPoll={4}ms, IdlePoll={5}ms, WakeDC={6:F0}W, Cooldown={7}s, PhaseLock={8}, EventShield={9}" -f $c.Profile, $c.TargetWord, $c.EffectiveCurrentMa, $cMode, $c.PollIntervalMs, $cIdlePoll, $cWakeDc, $cCool, $cPl, $cShield)
        }
        if ($procs.Count -gt 0 -and (Test-Path $StateFile)) {
            try {
                $stObj = Get-Content -Path $StateFile -Raw | ConvertFrom-Json
                $paceInfo = if ($stObj.Pace) { ", Pace=$($stObj.Pace)($($stObj.ActivePollMs)ms)" } else { "" }
                Write-Output ("Live Engine : State={0} ({1}), PawnIO={2}{3}, PhaseQuiet={4}ms, Wakes={5}, Reapplies={6}, ShieldPauses={7}" -f $stObj.State, $stObj.Detail, $(if ($stObj.PawnIoOpen) { "OPEN" } else { "CLOSED" }), $paceInfo, $stObj.PhaseQuietMs, $stObj.SmartWakes, $stObj.Reapplies, $stObj.ShieldPauses)
            } catch { }
        } elseif ($procs.Count -eq 0 -and (Test-Path $StateFile)) {
            Remove-Item -Path $StateFile -Force -ErrorAction SilentlyContinue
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

    { $_ -in @("ExportReport", "Report") } {
        $repFileName = "SmbusIinFix_Report_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".txt"
        $defaultDir  = (Get-Location).Path
        # Never default to writing inside ACL-protected ProgramData/SystemRoot/ProgramFiles (non-admin Users are read-only there)
        if ($defaultDir -like "$InstallDir*" -or $defaultDir -like "$env:SystemRoot*" -or $defaultDir -like "$env:ProgramFiles*") {
            $desk = [Environment]::GetFolderPath("Desktop")
            $defaultDir = if ($desk -and (Test-Path $desk)) { $desk } else { $env:TEMP }
        }
        $outPath = if ($ReportPath) { $ReportPath } else { Join-Path $defaultDir $repFileName }
        $sb = New-Object System.Text.StringBuilder
        $vInfo = Get-AcerNitroVariantInfo
        $guidance = Get-SmbusModelGuidance -Variant $vInfo.Variant

        $osVerTxt = "Unknown"
        try {
            $cv = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction SilentlyContinue
            if ($cv) {
                $pName = [string]$cv.ProductName
                $bNum  = 0
                [void][int]::TryParse([string]$cv.CurrentBuildNumber, [ref]$bNum)
                if ($bNum -ge 22000 -and $pName -match 'Windows 10') { $pName = $pName -replace 'Windows 10', 'Windows 11' }
                $disp = if ($cv.DisplayVersion) { [string]$cv.DisplayVersion } else { [string]$cv.ReleaseId }
                $ubr  = if ($null -ne $cv.UBR) { "." + [string]$cv.UBR } else { "" }
                $osVerTxt = ("{0} {1} (Build {2}{3})" -f $pName, $disp, $cv.CurrentBuildNumber, $ubr).Trim()
            }
        } catch { }

        $pawnVer = "Not Found"
        try {
            $pDll = Join-Path $env:ProgramFiles "PawnIO\PawnIOLib.dll"
            if (Test-Path $pDll) {
                $vi = (Get-Item $pDll).VersionInfo
                $pawnVer = if ($vi.FileVersion) { "Installed ($($vi.FileVersion))" } else { "Installed" }
            }
        } catch { }

        [void]$sb.AppendLine("==================================================================")
        [void]$sb.AppendLine(("SmbusIinFix Diagnostic Report (v{0} | Upstream Base v{1})" -f $ScriptVersion, $UpstreamBaseVersion))
        [void]$sb.AppendLine(("Generated UTC : {0}" -f (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm:ssZ")))
        [void]$sb.AppendLine("==================================================================")
        [void]$sb.AppendLine(("Model         : {0}" -f $vInfo.Model))
        [void]$sb.AppendLine(("Variant       : {0}" -f $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" })))
        [void]$sb.AppendLine(("BaseBoard     : {0}" -f $vInfo.BaseBoard))
        [void]$sb.AppendLine(("BIOS          : {0}" -f $vInfo.BiosVer))
        [void]$sb.AppendLine(("Guidance      : {0} (Rec={1}, ModelMax={2})" -f $guidance.Chassis, $guidance.RecommendedProfile, $guidance.MaxSafeProfile))
        [void]$sb.AppendLine(("Windows OS    : {0}" -f $osVerTxt))
        [void]$sb.AppendLine(("PowerShell    : {0}" -f $PSVersionTable.PSVersion.ToString()))
        [void]$sb.AppendLine(("PawnIO        : {0}" -f $pawnVer))
        [void]$sb.AppendLine(("Install Dir   : Exists={0}" -f (Test-Path $InstallDir)))

        $procs = @(Get-DaemonProcesses)
        if ($procs.Count -eq 0) {
            # Non-admin sessions cannot read SYSTEM process CommandLine via WMI -> fall back to state/PID file + Get-Process
            $fallbackPid = 0
            try {
                if (Test-Path $StateFile) {
                    $stTmp = Get-Content -Path $StateFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
                    if ($stTmp -and $stTmp.Pid) { $fallbackPid = [int]$stTmp.Pid }
                }
                if ($fallbackPid -le 0 -and (Test-Path $PidFile)) {
                    [void][int]::TryParse((Get-Content -Path $PidFile -Raw -ErrorAction SilentlyContinue).Trim(), [ref]$fallbackPid)
                }
                if ($fallbackPid -gt 0) {
                    $fp = Get-Process -Id $fallbackPid -ErrorAction SilentlyContinue
                    if ($fp -and $fp.ProcessName -match 'powershell') { $procs = @($fp) }
                }
            } catch { }
        }
        [void]$sb.AppendLine(("Daemon Running: {0} (Count={1})" -f ($procs.Count -gt 0), $procs.Count))
        if ($procs.Count -gt 0) {
            foreach ($pr in $procs) {
                try {
                    [void]$sb.AppendLine(("  PID={0} | WS={1:N1} MB | Handles={2} | Threads={3}" -f $pr.Id, ($pr.WorkingSet64 / 1MB), $pr.HandleCount, $pr.Threads.Count))
                } catch { }
            }
        }

        try {
            $tk = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($tk) {
                [void]$sb.AppendLine(("Scheduled Task: {0} (State={1})" -f $TaskName, $tk.State))
            } else {
                [void]$sb.AppendLine("Scheduled Task: Not found (or requires Admin to query)")
            }
        } catch {
            [void]$sb.AppendLine("Scheduled Task: Unavailable")
        }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- config.json ---")
        if (Test-Path $ConfigPath) {
            [void]$sb.AppendLine((Get-Content -Path $ConfigPath -Raw -ErrorAction SilentlyContinue).Trim())
        } else { [void]$sb.AppendLine("(not found)") }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- daemon_state.json ---")
        if (Test-Path $StateFile) {
            [void]$sb.AppendLine((Get-Content -Path $StateFile -Raw -ErrorAction SilentlyContinue).Trim())
        } else { [void]$sb.AppendLine("(not found)") }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- session_stats.json ---")
        if (Test-Path $StatsFile) {
            [void]$sb.AppendLine((Get-Content -Path $StatsFile -Raw -ErrorAction SilentlyContinue).Trim())
        } else { [void]$sb.AppendLine("(not found)") }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- System Event Log (Last 24h: ACPI 13/15, BugCheck, WHEA) ---")
        try {
            $evSince = (Get-Date).AddHours(-24)
            $evts = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $evSince } -ErrorAction Stop |
                Where-Object { ($_.ProviderName -eq 'ACPI' -and ($_.Id -in @(13, 15))) -or ($_.ProviderName -match 'BugCheck|WHEA') })
            $c13 = @($evts | Where-Object { $_.ProviderName -eq 'ACPI' -and $_.Id -eq 13 }).Count
            $c15 = @($evts | Where-Object { $_.ProviderName -eq 'ACPI' -and $_.Id -eq 15 }).Count
            $cBc = @($evts | Where-Object { $_.ProviderName -match 'BugCheck|WHEA' }).Count
            [void]$sb.AppendLine(("Counts (24h): ACPI_13={0}, ACPI_15={1}, BugCheck/WHEA={2}" -f $c13, $c15, $cBc))
            foreach ($ev in ($evts | Select-Object -First 15)) {
                $msgOne = (($ev.Message -replace '\r?\n', ' ') -replace '\s+', ' ').Trim()
                if ($msgOne.Length -gt 120) { $msgOne = $msgOne.Substring(0, 120) + "..." }
                [void]$sb.AppendLine(("  {0} | {1} ID={2} | {3}" -f $ev.TimeCreated.ToString("yyyy-MM-dd HH:mm:ss"), $ev.ProviderName, $ev.Id, $msgOne))
            }
        } catch {
            [void]$sb.AppendLine("(Skipped: System Event Log unavailable in this session)")
        }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- Last 25 Daemon Log Lines ---")
        if (Test-Path $LogFile) {
            foreach ($ln in @(Get-Content -Path $LogFile -Tail 25 -ErrorAction SilentlyContinue)) {
                [void]$sb.AppendLine($ln)
            }
        } else { [void]$sb.AppendLine("(not found)") }

        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- Last 15 CSV Telemetry Rows ---")
        if (Test-Path $HistoryCsvFile) {
            $hdr = Get-Content -Path $HistoryCsvFile -TotalCount 1 -ErrorAction SilentlyContinue
            if ($hdr) { [void]$sb.AppendLine($hdr) }
            foreach ($ln in @(Get-Content -Path $HistoryCsvFile -Tail 15 -ErrorAction SilentlyContinue)) {
                if ($ln -ne $hdr) { [void]$sb.AppendLine($ln) }
            }
        } else { [void]$sb.AppendLine("(not found)") }

        # Sanitize personal username / computer name before writing
        $reportText = $sb.ToString()
        if ($env:USERPROFILE) { $reportText = $reportText -replace [regex]::Escape($env:USERPROFILE), '<USERPROFILE>' }
        if ($env:USERNAME)    { $reportText = $reportText -replace ('(?i)\b' + [regex]::Escape($env:USERNAME) + '\b'), '<USER>' }
        if ($env:COMPUTERNAME){ $reportText = $reportText -replace ('(?i)\b' + [regex]::Escape($env:COMPUTERNAME) + '\b'), '<PC>' }

        $parentDir = Split-Path -Parent $outPath
        if ($parentDir -and (-not (Test-Path $parentDir))) {
            New-Item -Path $parentDir -ItemType Directory -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($outPath, $reportText, (New-Object System.Text.UTF8Encoding($false)))
        Write-Output ("Diagnostic report exported (sanitized, no personal info): {0}" -f $outPath)
        Write-Output "You can safely attach or paste this file when opening a GitHub Issue."
    }

    "CheckUpstream" {
        Invoke-UpstreamReleaseCheck
    }

    "CheckUpdate" {
        Invoke-UpstreamReleaseCheck
    }
}
