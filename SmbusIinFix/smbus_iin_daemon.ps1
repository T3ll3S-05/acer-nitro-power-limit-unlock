# smbus_iin_daemon.ps1
# Version: 0.4.6-fork (based on upstream v0.3.0)
# SmbusIinFix - Compal EC SMBus SMPR Charger IC IIN_HOST Watchdog
# Targets Acer Nitro ANV16-42 / ANV16-61 / ANV17-41 / ANV17-61 (KH62H / KH62K)
# and Intel Compal variants (ANV16S-71 $KH63U / ANV16-71 $KH62T).
# Keeps TI BQ24780S Charger IC IIN_HOST (reg 0x3F) raised via EC SMBus (SMPR 0x08/0x09)
# using PawnIO + signed LpcACPIEC.bin (Core Isolation / Memory Integrity compatible).
#
# v0.4.6-fork Architecture (Adaptive Dual-Pace Always-On Default + Outlier-Safe PhaseLock + Thermal EC Guard + Dynamic ACPI Thermal + OS Event Shield):
#   - Mode = "AlwaysOn" (default):
#       * Keeps IIN_HOST raised continuously on barrel AC using Adaptive Dual-Pace polling:
#           - Load Pace (150 ms + up to 3800 ms quiet): dGPU >= 28 W, Est. DC >= 78 W, +20 W ramp (>= 68 W),
#             warm/hot silicon (>= 75 C GPU), or any discharge. Starts in Load Pace for 10 s calibration.
#           - Idle Pace (500 ms interruptible in 100 ms zero-EC slices + up to 4200 ms quiet):
#             desktop, browser, media playback, and external displays (~90%+ less EC traffic than v0.3.0). Any load ramp,
#             3D launch, discharge, or >= 40 mWh drop cancels the 500 ms wait in <= 100 ms immediately.
#       * Thermal-Aggressive EC Guard: tightens quiet sleep to <= 2000 ms at >= 80 C GPU / >= 84 C CPU
#         (<= 1200 ms at >= 84 C GPU / >= 88 C CPU), uses dynamic wildcard ACPI thermal zone discovery
#         (AMD & Intel), outlier-resistant cold PhaseQuiet window (2nd-min), gentle cold step-down, and
#         2-strike hot recalibration.
#   - Mode = "Smart" (optional):
#       * Zero EC / PawnIO traffic in EcoStandby; wakes on >= 112 W DC instant, +15 W ramp at >= 96 W,
#         >= 0.15 W drain, >= 40 mWh drop, or sustained >= 102 W DC / (dGPU >= 28 W & Est. DC >= 74 W)
#         / (dGPU >= 18 W & Est. DC >= 92 W for Intel HX + light GPU).
#       * Adaptive cooldown: 5 s when closing a game; 20 s in-game grace when dGPU >= 25 W & Est. DC >= 65 W.
#   - OS Event Shield (SystemEventShieldV1, Session-0 safe, zero EC calls):
#       * Automatically closes PawnIO and pauses EC writes for 1.5-5 s during ACPI/EC storm events:
#         Suspend/Resume, Lid (skipped with external display), Display Off/On, NitroSense /
#         Power Plan & Power Mode switches (ignores Windows Game Mode focus transitions mode >= 5),
#         Energy Saver toggle, Win+L Lock/Unlock, and Fast User Switching.
#   - Phase-Locked Self-Calibrating EC Engine (SmbusIinEcBridgeV7):
#       * Atomic 2-burst SMBus transactions + spin-throttled waits + 25 ms post-write settle + EC clock-edge sync.

param(
    [string]$ConfigPath = "",
    [switch]$DiagnosticOnly,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ScriptVersion       = "0.4.6-fork"
$UpstreamBaseVersion = "0.3.0"

$InstallDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) {
    $ConfigPath = Join-Path $InstallDir "config.json"
}
$BlobPath       = Join-Path $InstallDir "LpcACPIEC.bin"
$LogFile        = Join-Path $InstallDir "smbus_iin_daemon.log"
$PidFile        = Join-Path $InstallDir "smbus_iin_daemon.pid"
$StateFile      = Join-Path $InstallDir "daemon_state.json"
$StatsFile      = Join-Path $InstallDir "session_stats.json"
$HistoryCsvFile = Join-Path $InstallDir "telemetry_history.csv"
$ResetStatsFlag = Join-Path $InstallDir "reset_stats.flag"
$StopFlagFile   = Join-Path $InstallDir "stop.flag"
$ProcessStartUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime()

# Hardware constants (Compal EC SMPR / TI BQ24780S with 5 mOhm Rac)
[byte]$SmbusChannel    = 0x00
[byte]$ChargerSlave    = 0x12
[byte]$RegMfgId        = 0xFE
[byte]$RegDevId        = 0xFF
[byte]$RegIinHost      = 0x3F
[uint16]$ExpectedMfgId = 0x0040
[uint16]$ExpectedDevId = 0x0038
[byte]$ExpectedEc04    = 0x06

# Absolute hard safety bounds for 5 mOhm shunt (never allow > 0x1200 / ~180 W DC)
[uint16]$MinSafeTarget = 0x0C00
[uint16]$MaxSafeTarget = 0x1200
[uint16]$MinStockRead  = 0x0800
[uint16]$MaxStockRead  = 0x1200

# Retry, verification, and periodic telemetry settings
$DefaultPollMs       = 150
$DefaultIdlePollMs   = 500
$MinPollMs           = 50
$MaxPollMs           = 2000
$MaxReadRetries      = 5
$ReadRetryDelayMs    = 25
$MaxWriteVerifyTries = 3
$StatusIntervalSec   = 300

# Echo logs to console in -DiagnosticOnly or interactive portable sessions (silent under SYSTEM / -NonInteractive)
$IsSystemAccount     = ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "S-1-5-18")
$IsNonInteractiveArg = @([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' }).Count -gt 0
$WriteToConsole      = $DiagnosticOnly.IsPresent -or ([Environment]::UserInteractive -and (-not $IsSystemAccount) -and (-not $IsNonInteractiveArg))

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
    $line = "$ts [$Level] $Message"
    # In -DiagnosticOnly mode, write ONLY to console so -Action Status does not pollute daemon history or contend on the log file
    if (-not $DiagnosticOnly) {
        try {
            if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 524288)) {
                $oldLog = Join-Path $InstallDir "smbus_iin_daemon.old.log"
                Move-Item -Path $LogFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
            }
            Add-Content -Path $LogFile -Value $line -ErrorAction SilentlyContinue
        } catch { }
    }
    if ($WriteToConsole) {
        # Use Write-Host (never Write-Output) so log lines never pollute function return pipelines
        Write-Host $line
    }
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
        "ANV16-42"  = @{ Chassis = "16-inch Standard (AMD Hawk/Krackan, KH62H/KH62K)"; GpuTgp = "up to 95W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1200; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
        "ANV16-61"  = @{ Chassis = "16-inch Standard (AMD Strix/Krackan, KH62H/KH62K)"; GpuTgp = "85-95W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1200; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
        "ANV17-41"  = @{ Chassis = "17-inch Standard (AMD Hawk/Krackan, KH62H/KH62K)"; GpuTgp = "85-95W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1200; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
        "ANV17-61"  = @{ Chassis = "17-inch Standard (AMD Strix/Krackan, KH62H/KH62K)"; GpuTgp = "85-95W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1200; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
        "ANV16-71"  = @{ Chassis = "16-inch Standard (Intel Raptor Lake-HX, KH62T)"; GpuTgp = "85W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1200; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
        "ANV16S-71" = @{ Chassis = "16-inch SLIM 20mm (Intel Core H, KH63U)"; GpuTgp = "85W"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1100; Max180BrickWord = [uint16]0x1100; SlimChassis = $true }
    }
    if ($Variant -and $table.ContainsKey($Variant)) {
        return $table[$Variant]
    }
    return @{ Chassis = "Unlisted / Custom Compal"; GpuTgp = "Unknown"; StockBrick = "135W"; RecommendedProfile = "160W"; MaxSafeWord = [uint16]0x1100; Max180BrickWord = [uint16]0x1100; SlimChassis = $false }
}

function Assert-SmbusVariantCompatibility {
    param([bool]$AllowOverride = $false, [bool]$IsReadOnlyDiag = $false)
    $info = Get-AcerNitroVariantInfo
    $varText = if ($info.Variant) { $info.Variant } else { "UNKNOWN" }
    Write-Log ("SYSTEM: Model='{0}', BaseBoard='{1}', BIOS='{2}', DetectedVariant='{3}'" -f $info.Model, $info.BaseBoard, $info.BiosVer, $varText)

    $supported  = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
    $useHook    = @("ANV16-41")
    $useActp    = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
    $factory180 = @("ANV16-A31")

    if ($info.Variant -in $supported) { return $info }

    $reason = if ($info.Variant -in $useHook) {
        "Detected $($info.Variant) (Compal ProjectHookDxe). Use ProjectHookFix instead of SmbusIinFix!"
    } elseif ($info.Variant -in $useActp) {
        "Detected $($info.Variant) (Quanta EC). Use ACTPFix instead of SmbusIinFix!"
    } elseif ($info.Variant -in $factory180) {
        "Detected $($info.Variant) which ships with factory 180W (ACTP=0x07) - no fix needed."
    } else {
        "Laptop variant '$varText' (Model='$($info.Model)') is not in the verified SmbusIinFix list ($($supported -join ', '))."
    }

    if ($AllowOverride) {
        Write-Log ("VARIANT OVERRIDE (-Force / AllowUnsupportedModel): " + $reason) "WARN"
        return $info
    } elseif ($IsReadOnlyDiag) {
        Write-Log ("VARIANT WARNING (read-only diagnostic): " + $reason) "WARN"
        return $info
    } else {
        throw ("VARIANT SAFETY ABORT: " + $reason + " Pass -Force (or set AllowUnsupportedModel=true in config.json) only if you have verified TI BQ24780S + 5 mOhm SMPR compatibility.")
    }
}

function Format-ApproxWatts {
    param([uint16]$WordVal)
    $effMa = ([int]$WordVal) * 2
    $watts = [Math]::Round(($effMa * 19.5) / 1000.0)
    return ("{0} mA @ 5mOhm, ~{1} W @ 19.5V" -f $effMa, $watts)
}

function Get-ProfileNameFromWord {
    param([uint16]$WordVal, [string]$FallbackName)
    switch ($WordVal) {
        0x0F00 { return "150W" }
        0x1000 { return "160W" }
        0x1100 { return "170W" }
        0x1200 { return "180W" }
        default { return $FallbackName }
    }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-SharedMutex {
    param([string]$Name)
    $sec = New-Object System.Security.AccessControl.MutexSecurity
    $everyone = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::WorldSid, $null)
    $rule = New-Object System.Security.AccessControl.MutexAccessRule($everyone, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
    $sec.AddAccessRule($rule)
    $createdNew = $false
    try {
        return New-Object System.Threading.Mutex($false, $Name, [ref]$createdNew, $sec)
    } catch {
        return New-Object System.Threading.Mutex($false, $Name)
    }
}

function Get-PawnIoDllPath {
    # Prefer official system PawnIO installation paths before any local folder copy
    $reg = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO" -Name InstallLocation -ErrorAction SilentlyContinue
    if ($reg -and $reg.InstallLocation) {
        $p = Join-Path $reg.InstallLocation "PawnIOLib.dll"
        if (Test-Path $p) { return $p }
    }
    $pf86 = ${env:ProgramFiles(x86)}
    $candidates = @(
        (Join-Path $env:ProgramFiles "PawnIO\PawnIOLib.dll"),
        (Join-Path $pf86 "PawnIO\PawnIOLib.dll"),
        "C:\Program Files\PawnIO\PawnIOLib.dll",
        (Join-Path $InstallDir "PawnIOLib.dll")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

function Initialize-LpcAcpiEcBlob {
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    if (-not (Test-Path $BlobPath)) {
        $subBin = Get-ChildItem -Path $InstallDir -Filter "LpcACPIEC.bin" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($subBin) {
            Copy-Item -Path $subBin.FullName -Destination $BlobPath -Force
        }
    }

    if (-not (Test-Path $BlobPath)) {
        $localZips = Get-ChildItem -Path $InstallDir -Filter "*.zip" -File -ErrorAction SilentlyContinue
        foreach ($zf in $localZips) {
            try {
                $zip = [System.IO.Compression.ZipFile]::OpenRead($zf.FullName)
                try {
                    $entry = $zip.Entries | Where-Object { $_.Name -eq "LpcACPIEC.bin" } | Select-Object -First 1
                    if ($entry) {
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $BlobPath, $true)
                        break
                    }
                } finally {
                    $zip.Dispose()
                }
            } catch { }
        }
    }

    if (-not (Test-Path $BlobPath)) {
        Write-Log "LpcACPIEC.bin not found locally; downloading official signed module from namazso/PawnIO.Modules..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $downloadUrl = $null
        $isDirectBin = $false

        try {
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/namazso/PawnIO.Modules/releases/latest" `
                -Headers @{ "User-Agent" = "SmbusIinFix/$ScriptVersion" } -UseBasicParsing -TimeoutSec 15
            $binAsset = $release.assets | Where-Object { $_.name -eq "LpcACPIEC.bin" } | Select-Object -First 1
            if ($binAsset -and $binAsset.browser_download_url) {
                $downloadUrl = [string]$binAsset.browser_download_url
                $isDirectBin = $true
            } else {
                $zipAsset = $release.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1
                if ($zipAsset -and $zipAsset.browser_download_url) {
                    $downloadUrl = [string]$zipAsset.browser_download_url
                }
            }
        } catch {
            Write-Log ("PawnIO.Modules GitHub API lookup failed, using fallback 0.2.12 URL: " + $_.Exception.Message) "WARN"
        }

        if (-not $downloadUrl) {
            $downloadUrl = "https://github.com/namazso/PawnIO.Modules/releases/download/0.2.12/release_0_2_12.zip"
        }

        if ($isDirectBin) {
            Invoke-WebRequest -Uri $downloadUrl -OutFile $BlobPath -UseBasicParsing -TimeoutSec 30
        } else {
            $tmpZip = Join-Path $env:TEMP ("PawnIO_Modules_" + [Guid]::NewGuid().ToString("N") + ".zip")
            try {
                Invoke-WebRequest -Uri $downloadUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
                $zip = [System.IO.Compression.ZipFile]::OpenRead($tmpZip)
                try {
                    $entry = $zip.Entries | Where-Object { $_.Name -eq "LpcACPIEC.bin" } | Select-Object -First 1
                    if (-not $entry) { throw "LpcACPIEC.bin not found in downloaded archive." }
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $BlobPath, $true)
                } finally {
                    $zip.Dispose()
                }
            } finally {
                Remove-Item -Path $tmpZip -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $bytes = [System.IO.File]::ReadAllBytes($BlobPath)
    if ($bytes.Length -lt 64) {
        throw "LpcACPIEC.bin is too small/corrupt ($($bytes.Length) bytes)."
    }
    if ($bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B) {
        throw "LpcACPIEC.bin appears to be a .zip file (PK header), not the extracted .bin module."
    }
    return ,$bytes
}

function Read-Config {
    param(
        [string]$Path,
        [hashtable]$ModelGuidance = $null,
        [bool]$ForceOverride = $false
    )
    $cfg = @{
        Profile                = "160W"
        TargetWord             = [uint16]0x1000
        PollIntervalMs         = $DefaultPollMs
        IdlePollIntervalMs     = $DefaultIdlePollMs
        StandbyIntervalMs      = 1500
        Mode                   = "AlwaysOn"
        WakeDcWatts            = 102.0
        IdleCooldownSec        = 5
        PhaseLockEnabled       = $true
        EventShieldEnabled     = $true
        AllowUnsupportedModel  = $false
        AllowHighPowerOverride = $false
    }
    if (Test-Path $Path) {
        $raw = Get-Content -Path $Path -Raw | ConvertFrom-Json
        if ($raw.Profile) { $cfg.Profile = ([string]$raw.Profile).Trim() }
        if ($null -ne $raw.TargetWord) {
            if ($raw.TargetWord -is [string]) {
                $tw = $raw.TargetWord.Trim()
                if ($tw.StartsWith("0x", [System.StringComparison]::OrdinalIgnoreCase)) {
                    $cfg.TargetWord = [uint16][Convert]::ToUInt16($tw, 16)
                } else {
                    $cfg.TargetWord = [uint16]$tw
                }
            } else {
                $cfg.TargetWord = [uint16]$raw.TargetWord
            }
        }
        if ($null -ne $raw.PollIntervalMs)         { $cfg.PollIntervalMs         = [int]$raw.PollIntervalMs }
        if ($null -ne $raw.IdlePollIntervalMs)     { $cfg.IdlePollIntervalMs     = [int]$raw.IdlePollIntervalMs }
        if ($null -ne $raw.StandbyIntervalMs)      { $cfg.StandbyIntervalMs      = [int]$raw.StandbyIntervalMs }
        if ($raw.Mode)                             { $cfg.Mode                   = ([string]$raw.Mode).Trim() }
        if ($null -ne $raw.WakeDcWatts)            { $cfg.WakeDcWatts            = [double]$raw.WakeDcWatts }
        if ($null -ne $raw.IdleCooldownSec)        { $cfg.IdleCooldownSec        = [int]$raw.IdleCooldownSec }
        if ($null -ne $raw.PhaseLockEnabled)       { $cfg.PhaseLockEnabled       = [bool]$raw.PhaseLockEnabled }
        if ($null -ne $raw.EventShieldEnabled)     { $cfg.EventShieldEnabled     = [bool]$raw.EventShieldEnabled }
        if ($null -ne $raw.AllowUnsupportedModel)  { $cfg.AllowUnsupportedModel  = [bool]$raw.AllowUnsupportedModel }
        if ($null -ne $raw.AllowHighPowerOverride) { $cfg.AllowHighPowerOverride = [bool]$raw.AllowHighPowerOverride }
    }

    # Legacy v0.2.0 migration ("180W" label used to map to 0x1100 -> real 170W)
    if ($cfg.Profile -eq "180W" -and $cfg.TargetWord -eq [uint16]0x1100) {
        $cfg.Profile = "170W"
    }
    # Normalize known standard words so Profile label always matches TargetWord
    $cfg.Profile = Get-ProfileNameFromWord -WordVal $cfg.TargetWord -FallbackName $cfg.Profile

    if ($cfg.Mode -notin @("Smart", "AlwaysOn")) {
        $cfg.Mode = "AlwaysOn"
    }
    if ($cfg.WakeDcWatts     -lt 70.0 -or $cfg.WakeDcWatts     -gt 120.0) { $cfg.WakeDcWatts     = 102.0 }
    if ($cfg.IdleCooldownSec -lt 3    -or $cfg.IdleCooldownSec -gt 300)   { $cfg.IdleCooldownSec = 5 }

    if (([int]$cfg.TargetWord -band 0x003F) -ne 0) {
        throw ("Invalid TargetWord 0x{0:X4}: lower 6 bits must be 0." -f $cfg.TargetWord)
    }
    if ($cfg.TargetWord -lt $MinSafeTarget -or $cfg.TargetWord -gt $MaxSafeTarget) {
        throw ("TargetWord 0x{0:X4} is outside hard safe 5 mOhm shunt range (0x{1:X4}..0x{2:X4}, max ~180 W DC)." -f $cfg.TargetWord, $MinSafeTarget, $MaxSafeTarget)
    }
    if ($ModelGuidance -and ($cfg.TargetWord -gt $ModelGuidance.MaxSafeWord)) {
        if (-not ($ForceOverride -or $cfg.AllowHighPowerOverride)) {
            throw ("TargetWord 0x{0:X4} exceeds model safe recommendation 0x{1:X4} for {2}. Set AllowHighPowerOverride=true (or reinstall with -Force) only with a 230 W adapter and active cooling." -f $cfg.TargetWord, $ModelGuidance.MaxSafeWord, $ModelGuidance.Chassis)
        }
    }
    if ($cfg.PollIntervalMs -lt $MinPollMs -or $cfg.PollIntervalMs -gt $MaxPollMs) {
        $cfg.PollIntervalMs = $DefaultPollMs
    }
    if ($cfg.IdlePollIntervalMs -lt $cfg.PollIntervalMs -or $cfg.IdlePollIntervalMs -gt 1000) {
        $cfg.IdlePollIntervalMs = [Math]::Max($cfg.PollIntervalMs, $DefaultIdlePollMs)
    }
    if ($cfg.StandbyIntervalMs -lt 500 -or $cfg.StandbyIntervalMs -gt 10000) {
        $cfg.StandbyIntervalMs = 1500
    }
    return $cfg
}

function Clear-StaleStartupStopFlag {
    if (-not (Test-Path $StopFlagFile)) { return }
    try {
        $item = Get-Item -Path $StopFlagFile -ErrorAction Stop
        # Clear stale stop.flag left over before this process started; preserve fresh stop signals
        if ($item.LastWriteTimeUtc -lt $ProcessStartUtc.AddSeconds(-2)) {
            Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Test-StopRequested {
    # Once startup stale-flag cleanup has run, any stop.flag is always honored unconditionally (immune to NTP backward jumps)
    return (Test-Path $StopFlagFile)
}

if (-not (Test-IsAdministrator)) {
    Write-Log "Administrator / SYSTEM privileges are required." "ERROR"
    exit 10
}

# Single-instance guard FIRST (before touching stop.flag, config, logs, or C# compiler; protects Fast User Switching / duplicate LogonTrigger)
$daemonMutex = $null
$daemonOwned = $false
if (-not $DiagnosticOnly) {
    $daemonMutex = New-SharedMutex -Name "Global\SmbusIinFix_Daemon"
    try {
        $daemonOwned = $daemonMutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $daemonOwned = $true
    }
    if (-not $daemonOwned) {
        $daemonMutex.Dispose()
        exit 0
    }
}

# Read initial config, verify laptop variant, locate PawnIO, and load LpcACPIEC.bin inside try/catch so headless SYSTEM startup errors are always logged
try {
    if (-not $DiagnosticOnly) { Clear-StaleStartupStopFlag }
    $preCfg        = Read-Config -Path $ConfigPath -ForceOverride:$Force.IsPresent
    $variantInfo   = Assert-SmbusVariantCompatibility -AllowOverride:($Force.IsPresent -or $preCfg.AllowUnsupportedModel) -IsReadOnlyDiag:$DiagnosticOnly.IsPresent
    $modelGuidance = Get-SmbusModelGuidance -Variant $variantInfo.Variant
    $cfg           = Read-Config -Path $ConfigPath -ModelGuidance $modelGuidance -ForceOverride:$Force.IsPresent
    $cfgLastWrite  = if (Test-Path $ConfigPath) { (Get-Item $ConfigPath).LastWriteTimeUtc } else { [DateTime]::MinValue }

    $libPath = Get-PawnIoDllPath
    if (-not $libPath) {
        Write-Log "PawnIOLib.dll not found. Install PawnIO from https://pawnio.eu first." "ERROR"
        if ($null -ne $daemonMutex) {
            if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
            $daemonMutex.Dispose()
        }
        exit 11
    }

    $blobBytes = Initialize-LpcAcpiEcBlob
} catch {
    Write-Log ("FATAL (startup): " + $_.Exception.Message) "ERROR"
    if ($null -ne $daemonMutex) {
        if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
        $daemonMutex.Dispose()
    }
    exit 1
}

if (-not ("SmbusIinEcBridgeV7" -as [type])) {
    $cs = @"
using System;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class EcBusyForOsException : Exception {
    public byte EcStatus { get; private set; }
    public EcBusyForOsException(byte status)
        : base(string.Format(CultureInfo.InvariantCulture, "EC port busy for OS/ACPI (status=0x{0:X2}); yielding politely.", status)) {
        EcStatus = status;
    }
}

public sealed class SystemEventShieldV1 : IDisposable {
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate uint DeviceNotifyCallbackRoutine(IntPtr Context, uint Type, IntPtr Setting);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate void EffectivePowerModeCallback(int Mode, IntPtr Context);

    [StructLayout(LayoutKind.Sequential)]
    private struct DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
        public IntPtr Callback;
        public IntPtr Context;
    }

    [DllImport("powrprof.dll")]
    private static extern uint PowerRegisterSuspendResumeNotification(uint Flags, ref DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS Recipient, out IntPtr RegistrationHandle);
    [DllImport("powrprof.dll")]
    private static extern uint PowerUnregisterSuspendResumeNotification(IntPtr RegistrationHandle);
    [DllImport("powrprof.dll")]
    private static extern uint PowerSettingRegisterNotification(ref Guid SettingGuid, uint Flags, ref DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS Recipient, out IntPtr RegistrationHandle);
    [DllImport("powrprof.dll")]
    private static extern uint PowerSettingUnregisterNotification(IntPtr RegistrationHandle);
    [DllImport("powrprof.dll")]
    private static extern uint PowerGetActiveScheme(IntPtr UserRootPowerKey, out IntPtr ActivePolicyGuid);
    [DllImport("powrprof.dll")]
    private static extern int PowerRegisterForEffectivePowerModeNotifications(uint Version, EffectivePowerModeCallback Callback, IntPtr Context, out IntPtr RegistrationHandle);
    [DllImport("powrprof.dll")]
    private static extern int PowerUnregisterFromEffectivePowerModeNotifications(IntPtr RegistrationHandle);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr hMem);
    [DllImport("kernel32.dll")]
    private static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool WTSQuerySessionInformationW(IntPtr hServer, uint sessionId, int wtsInfoClass, out IntPtr ppBuffer, out uint pBytesReturned);
    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr pMemory);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_List_SizeW(out uint pulLen, string pszFilter, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_ListW(string pszFilter, char[] Buffer, uint BufferLen, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);
    [DllImport("cfgmgr32.dll")]
    private static extern uint CM_Get_DevNode_Status(out uint pulStatus, out uint pulProblemNumber, uint dnDevInst, uint ulFlags);

    private const uint DEVICE_NOTIFY_CALLBACK = 2;
    private const uint PBT_APMSUSPEND         = 0x0004;
    private const uint PBT_APMRESUMESUSPEND   = 0x0007;
    private const uint PBT_APMRESUMEAUTOMATIC = 0x0012;
    private const uint PBT_POWERSETTINGCHANGE = 0x8013;

    private static readonly Guid GuidDisplay  = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");
    private static readonly Guid GuidScheme   = new Guid("245d8541-3943-4422-b025-13a784f679b7");
    private static readonly Guid GuidAcDc     = new Guid("5D3E9A59-E9D5-4B00-A6BD-FF34FF516548");
    private static readonly Guid GuidSaver    = new Guid("E00958C0-C213-4ACE-AC77-FECCED2EEEA5");
    private static readonly Guid GuidLid      = new Guid("BA3E0F4D-B817-4094-A2D1-D56379E6A0F3");

    private readonly object _sync = new object();
    private readonly Stopwatch _sw = Stopwatch.StartNew();
    private DeviceNotifyCallbackRoutine _cb;
    private EffectivePowerModeCallback _effCb;
    private IntPtr _hSuspend = IntPtr.Zero;
    private IntPtr _hEffMode = IntPtr.Zero;
    private readonly IntPtr[] _settingHandles = new IntPtr[5];
    private bool _disposed = false;

    private long _pauseUntilMs = 0;
    private string _pauseReason = "";
    private bool _isSuspended = false;
    private int _suspendTickCount = 0;
    private bool _resumeDetected = false;
    private bool _displayOff = false;
    private int _pauseEventCount = 0;
    private int _registeredCallbacks = 0;

    private bool _hasDispState = false;  private int _lastDispState = 1;
    private bool _hasPersGuid  = false;  private Guid _lastPersGuid = Guid.Empty;
    private bool _hasAcDc      = false;  private int _lastAcDc = 0;
    private bool _hasSaver     = false;  private int _lastSaver = 0;
    private bool _hasLid       = false;  private int _lastLid = 1;
    private bool _hasEffMode   = false;  private int _lastEffMode = -1;

    private bool _hasConsoleSid = false; private uint _lastConsoleSid = 0;
    private bool _hasLockFlags  = false; private int _lastLockFlags = -1;
    private bool _hasActiveSch  = false; private Guid _lastActiveSch = Guid.Empty;
    private long _lastPollTransMs = -1000L;

    public bool IsDisplayOff { get { lock (_sync) { return _displayOff; } } }
    public bool IsSuspended  { get { lock (_sync) { return _isSuspended; } } }
    public int PauseEventCount     { get { lock (_sync) { return _pauseEventCount; } } }
    public int RegisteredCallbacks { get { return _registeredCallbacks; } }

    public SystemEventShieldV1() {
        _cb = new DeviceNotifyCallbackRoutine(OnPowerCallback);
        var parms = new DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
            Callback = Marshal.GetFunctionPointerForDelegate(_cb),
            Context = IntPtr.Zero
        };

        try {
            IntPtr hs;
            if (PowerRegisterSuspendResumeNotification(DEVICE_NOTIFY_CALLBACK, ref parms, out hs) == 0 && hs != IntPtr.Zero) {
                _hSuspend = hs;
                _registeredCallbacks++;
            }
        } catch { }

        Guid[] guids = new Guid[] { GuidDisplay, GuidScheme, GuidAcDc, GuidSaver, GuidLid };
        for (int i = 0; i < guids.Length; i++) {
            try {
                Guid g = guids[i];
                IntPtr h;
                if (PowerSettingRegisterNotification(ref g, DEVICE_NOTIFY_CALLBACK, ref parms, out h) == 0 && h != IntPtr.Zero) {
                    _settingHandles[i] = h;
                    _registeredCallbacks++;
                }
            } catch { }
        }

        // Push callback for Windows 10/11 Effective Power Mode slider / NitroSense overlay (0 ms polling cost!)
        try {
            _effCb = new EffectivePowerModeCallback(OnEffectivePowerModeCallback);
            IntPtr he;
            if (PowerRegisterForEffectivePowerModeNotifications(2, _effCb, IntPtr.Zero, out he) == 0 && he != IntPtr.Zero) {
                _hEffMode = he;
                _registeredCallbacks++;
            }
        } catch { }

        // Prime initial WTS & Power Scheme baselines (never triggers pause on startup)
        PollTransitionsInternal(true);
    }

    private void OnEffectivePowerModeCallback(int mode, IntPtr context) {
        try {
            // Ignore Windows Game Mode (5) and Mixed Reality (6) foreground focus transitions:
            // Alt+Tab / fullscreen toggles fire these repeatedly without modifying EC power profiles.
            if (mode >= 5) return;
            lock (_sync) {
                if (_disposed) return;
                if (!_hasEffMode) {
                    _hasEffMode = true;
                    _lastEffMode = mode;
                } else if (mode != _lastEffMode) {
                    _lastEffMode = mode;
                    TriggerPauseLocked(4000, "Power Mode / NitroSense Switch");
                }
            }
        } catch { }
    }

    // Session-0-safe PnP Monitor check (<0.2 ms, 0 EC calls, 0 User32/GDI):
    // Returns true when an external display/TV (HDMI/DP/USB-C) is active so lid open/close in clamshell
    // gaming never forces an unnecessary EC pause (PBT_APMSUSPEND still protects if lid policy is Sleep).
    private static bool HasExternalDisplayConnected() {
        try {
            const string monClass = "{4d36e96e-e325-11ce-bfc1-08002be10318}";
            uint len;
            // 0x00000300 = CM_GETIDLIST_FILTER_CLASS (0x200) | CM_GETIDLIST_FILTER_PRESENT (0x100)
            if (CM_Get_Device_ID_List_SizeW(out len, monClass, 0x00000300) != 0 || len == 0) return false;
            char[] buf = new char[len];
            if (CM_Get_Device_ID_ListW(monClass, buf, len, 0x00000300) != 0) return false;
            int startedCount = 0;
            bool anyRemovableStarted = false;
            string[] ids = new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string id in ids) {
                uint inst, st, prob;
                if (CM_Locate_DevNodeW(out inst, id, 0) == 0 && CM_Get_DevNode_Status(out st, out prob, inst, 0) == 0) {
                    if ((st & 0x00000008) != 0 && prob == 0) { // DN_STARTED && no device problem
                        startedCount++;
                        if ((st & 0x00004000) != 0) anyRemovableStarted = true; // DN_REMOVABLE (external HDMI/DP/TV)
                    }
                }
            }
            return (startedCount >= 2) || anyRemovableStarted;
        } catch { return false; }
    }

    private void TriggerPauseLocked(int durationMs, string reason) {
        long target = _sw.ElapsedMilliseconds + durationMs;
        if (target > _pauseUntilMs) {
            _pauseUntilMs = target;
        }
        _pauseReason = reason;
        _pauseEventCount++;
    }

    private uint OnPowerCallback(IntPtr context, uint type, IntPtr setting) {
        try {
            lock (_sync) {
                if (_disposed) return 0;

                if (type == PBT_APMSUSPEND) {
                    _isSuspended = true;
                    _suspendTickCount = 0;
                    TriggerPauseLocked(60000, "System Suspend / Modern Standby");
                    return 0;
                }
                if (type == PBT_APMRESUMESUSPEND || type == PBT_APMRESUMEAUTOMATIC) {
                    _isSuspended = false;
                    _suspendTickCount = 0;
                    _resumeDetected = true;
                    // Explicitly replace the 60s suspend hold with a crisp 3.5s settle window
                    _pauseUntilMs = _sw.ElapsedMilliseconds + 3500;
                    _pauseReason = "System Resume Settle";
                    _pauseEventCount++;
                    return 0;
                }
                if (type == PBT_POWERSETTINGCHANGE && setting != IntPtr.Zero) {
                    Guid pg = (Guid)Marshal.PtrToStructure(setting, typeof(Guid));
                    uint dlen = (uint)Marshal.ReadInt32(setting, 16);

                    if (pg == GuidDisplay && dlen >= 4) {
                        int val = Marshal.ReadInt32(setting, 20);
                        if (!_hasDispState) {
                            _hasDispState = true;
                            _lastDispState = val;
                            _displayOff = (val == 0);
                        } else if (val != _lastDispState) {
                            _lastDispState = val;
                            _displayOff = (val == 0);
                            if (val == 0) {
                                TriggerPauseLocked(2500, "Display Off");
                            } else if (val == 1) {
                                if (_isSuspended) {
                                    // Display cannot wake while suspended -> recover immediately if resume callback was missed
                                    _isSuspended = false;
                                    _suspendTickCount = 0;
                                    _resumeDetected = true;
                                    _pauseUntilMs = _sw.ElapsedMilliseconds + 3500;
                                    _pauseReason = "System Resume Settle";
                                    _pauseEventCount++;
                                } else {
                                    TriggerPauseLocked(1500, "Display Wake");
                                }
                            }
                        }
                    } else if (pg == GuidScheme && dlen >= 16) {
                        Guid sg = (Guid)Marshal.PtrToStructure(IntPtr.Add(setting, 20), typeof(Guid));
                        if (!_hasPersGuid) {
                            _hasPersGuid = true;
                            _lastPersGuid = sg;
                        } else if (sg != _lastPersGuid) {
                            _lastPersGuid = sg;
                            TriggerPauseLocked(4000, "Power Plan / NitroSense Mode Switch");
                        }
                    } else if (pg == GuidSaver && dlen >= 4) {
                        int val = Marshal.ReadInt32(setting, 20);
                        if (!_hasSaver) {
                            _hasSaver = true;
                            _lastSaver = val;
                        } else if (val != _lastSaver) {
                            _lastSaver = val;
                            TriggerPauseLocked(2500, "Energy Saver Toggle");
                        }
                    } else if (pg == GuidLid && dlen >= 4) {
                        int val = Marshal.ReadInt32(setting, 20);
                        if (!_hasLid) {
                            _hasLid = true;
                            _lastLid = val;
                        } else if (val != _lastLid) {
                            _lastLid = val;
                            // Skip Lid pause when playing on an external monitor/TV (clamshell mode):
                            // WaitEcPortQuiet(40) handles the brief ~50ms _LID SCI safely, and PBT_APMSUSPEND
                            // still triggers full pause automatically if Windows Lid Close Action is Sleep.
                            if (!HasExternalDisplayConnected()) {
                                TriggerPauseLocked(1500, (val == 0) ? "Lid Closed" : "Lid Opened");
                            }
                        }
                    } else if (pg == GuidAcDc && dlen >= 4) {
                        int val = Marshal.ReadInt32(setting, 20);
                        if (!_hasAcDc) {
                            _hasAcDc = true;
                            _lastAcDc = val;
                        } else if (val != _lastAcDc) {
                            _lastAcDc = val;
                            TriggerPauseLocked(1200, "AC/DC Power Source Change");
                        }
                    }
                }
            }
        } catch { }
        return 0;
    }

    public void PollTransitions() {
        PollTransitionsInternal(false);
    }

    private void PollTransitionsInternal(bool baselineOnly) {
        long nowMs = _sw.ElapsedMilliseconds;
        if (!baselineOnly && (nowMs - _lastPollTransMs) < 250) return;
        _lastPollTransMs = nowMs;

        // 1. Active Console Session ID (detects Fast User Switching in Session 0 SYSTEM)
        uint sid = 0xFFFFFFFF;
        try { sid = WTSGetActiveConsoleSessionId(); } catch { }

        // 2. Console Session Lock/Unlock state (Win+L) via WTSSessionInfoEx (25)
        // WTSINFOEXW layout: Level (offset 0, 4B), alignment pad (4B for LARGE_INTEGER inside Data),
        // SessionId (offset 8, 4B), SessionState (offset 12, 4B), SessionFlags (offset 16, 4B: 0=LOCK, 1=UNLOCK)
        int lockFlags = -1;
        if (sid != 0xFFFFFFFF) {
            IntPtr buf; uint sz;
            try {
                if (WTSQuerySessionInformationW(IntPtr.Zero, sid, 25, out buf, out sz) && buf != IntPtr.Zero) {
                    try {
                        if (sz >= 20 && Marshal.ReadInt32(buf, 0) == 1) {
                            lockFlags = Marshal.ReadInt32(buf, 16);
                        }
                    } finally { WTSFreeMemory(buf); }
                }
            } catch { }
        }

        // 3. Active Windows Power Scheme GUID (detects NitroSense Quiet/Balanced/Performance/Turbo; ~0.1ms!)
        bool gotScheme = false;
        Guid curScheme = Guid.Empty;
        try {
            IntPtr pSch;
            if (PowerGetActiveScheme(IntPtr.Zero, out pSch) == 0 && pSch != IntPtr.Zero) {
                try {
                    curScheme = (Guid)Marshal.PtrToStructure(pSch, typeof(Guid));
                    gotScheme = true;
                } finally { LocalFree(pSch); }
            }
        } catch { }

        lock (_sync) {
            if (_disposed) return;

            if (sid != 0xFFFFFFFF) {
                if (!_hasConsoleSid) {
                    _hasConsoleSid = true;
                    _lastConsoleSid = sid;
                } else if (sid != _lastConsoleSid) {
                    _lastConsoleSid = sid;
                    _hasLockFlags = false; // reset lock baseline for new user session
                    if (!baselineOnly) TriggerPauseLocked(5000, "Fast User Switch");
                }
            }

            if (lockFlags != -1) {
                if (!_hasLockFlags) {
                    _hasLockFlags = true;
                    _lastLockFlags = lockFlags;
                } else if (lockFlags != _lastLockFlags) {
                    _lastLockFlags = lockFlags;
                    if (!baselineOnly) TriggerPauseLocked(4000, (lockFlags == 0) ? "Session Locked (Win+L)" : "Session Unlocked");
                }
            }

            if (gotScheme) {
                if (!_hasActiveSch) {
                    _hasActiveSch = true;
                    _lastActiveSch = curScheme;
                } else if (curScheme != _lastActiveSch) {
                    _lastActiveSch = curScheme;
                    if (!baselineOnly) TriggerPauseLocked(4000, "Power Scheme / NitroSense Mode Switch");
                }
            }
        }
    }

    public void OnWallOrMonoJumpDetected() {
        lock (_sync) {
            if (_disposed) return;
            if (_isSuspended) {
                _isSuspended = false;
                _suspendTickCount = 0;
                _resumeDetected = true;
                _pauseUntilMs = _sw.ElapsedMilliseconds + 3500;
                _pauseReason = "System Resume Settle";
                _pauseEventCount++;
            } else if (_sw.ElapsedMilliseconds < _pauseUntilMs) {
                // Preserve wake/resume detection even when an overlapping pause (e.g. Display Wake) delays the loop
                _resumeDetected = true;
            }
        }
    }

    public bool IsPaused(out string reason, out int remainingMs) {
        lock (_sync) {
            if (_isSuspended) {
                if (!_displayOff) {
                    _suspendTickCount++;
                    // ~15s of continuous live ticks with display ON -> aborted suspend / missed resume callback
                    if (_suspendTickCount >= 75) {
                        _isSuspended = false;
                        _suspendTickCount = 0;
                        _resumeDetected = true;
                        _pauseUntilMs = _sw.ElapsedMilliseconds + 3500;
                        _pauseReason = "System Resume Settle";
                        reason = _pauseReason;
                        remainingMs = 3500;
                        return true;
                    }
                } else {
                    _suspendTickCount = 0;
                }
                reason = "System Suspend / Modern Standby";
                remainingMs = 5000;
                return true;
            }
            _suspendTickCount = 0;
            long now = _sw.ElapsedMilliseconds;
            if (now < _pauseUntilMs) {
                reason = _pauseReason;
                remainingMs = (int)(_pauseUntilMs - now);
                return true;
            }
            reason = "";
            remainingMs = 0;
            return false;
        }
    }

    public bool ConsumeResumeFlag() {
        lock (_sync) {
            if (!_resumeDetected) return false;
            _resumeDetected = false;
            return true;
        }
    }

    public void Dispose() {
        lock (_sync) {
            if (_disposed) return;
            _disposed = true;
        }
        if (_hEffMode != IntPtr.Zero) {
            try { PowerUnregisterFromEffectivePowerModeNotifications(_hEffMode); } catch { }
            _hEffMode = IntPtr.Zero;
        }
        if (_hSuspend != IntPtr.Zero) {
            try { PowerUnregisterSuspendResumeNotification(_hSuspend); } catch { }
            _hSuspend = IntPtr.Zero;
        }
        for (int i = 0; i < _settingHandles.Length; i++) {
            if (_settingHandles[i] != IntPtr.Zero) {
                try { PowerSettingUnregisterNotification(_settingHandles[i]); } catch { }
                _settingHandles[i] = IntPtr.Zero;
            }
        }
        _effCb = null;
        _cb = null;
    }
}

public struct PowerTelemetrySample {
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

public sealed class SystemPowerTelemetryV1 : IDisposable {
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
    private struct DEVPROPKEY {
        public Guid fmtid;
        public uint pid;
    }

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_List_SizeW(out uint pulLen, string pszFilter, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_ID_ListW(string pszFilter, char[] Buffer, uint BufferLen, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_DevNode_PropertyW(uint dnDevInst, ref DEVPROPKEY PropertyKey, out uint PropertyType, byte[] PropertyBuffer, ref uint PropertyBufferSize, uint ulFlags);

    // DEVPKEY_Device_PowerData ({a45c254e-df1c-4efd-8020-67d146a850e0}, 32)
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

    // Throttle PDH Energy Meter queries (>= 350 ms apart) so rapid Active polls never read delta=0 (0.0W glitch)
    private readonly Stopwatch _pdhSw = Stopwatch.StartNew();
    private long _lastPdhMs = -1000L;
    private long _lastNvmlAuxMs = -1000L;
    private int _cachedDgpuUtil = 0;
    private int _cachedDgpuTemp = 0;
    private double _cachedApuW = -1.0;
    private double _cachedPkgW = -1.0;
    private double _cachedTotalW = -1.0;
    private double _cachedCpuTempC = -1.0;
    private string _cachedCpuTempZone = "";
    private bool _hasValidEnergyReading = false;
    private int _zeroPdhStreak = 0;

    // Only report HasEnergyMeter=true once a real non-zero power sample (>0.05 W) has been observed and counter is alive.
    // (Prevents false HasEnergyMeter=true when PdhAddEnglishCounterW accepts a non-existent instance name on Intel/LTSC!)
    public bool HasEnergyMeter {
        get { return (_cntApu != IntPtr.Zero || _cntPkg != IntPtr.Zero || _cntTotal != IntPtr.Zero) && _hasValidEnergyReading && (_zeroPdhStreak < 20); }
    }
    public bool HasNvml { get { return _nvmlInited; } }

    public SystemPowerTelemetryV1() {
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
            // Register all 3 standard Energy Meter paths (AMD Apu Power, Intel/AMD RAPL PKG, generic _Total)
            // because PdhAddEnglishCounterW can return 0 even when a specific instance doesn't exist on this CPU.
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(Apu Power)\Power", IntPtr.Zero, out c) == 0) _cntApu = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(RAPL_Package0_PKG)\Power", IntPtr.Zero, out c) == 0) _cntPkg = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Energy Meter(_Total)\Power", IntPtr.Zero, out c) == 0) _cntTotal = c;
            // Wildcard English PDH discovers ALL AMD & Intel ACPI thermal zones (TZ01, TZ00, THRM, TZS0, SEN1, etc.)
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(*)\Temperature", IntPtr.Zero, out c) == 0) _cntTzWild = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.TZ01)\Temperature", IntPtr.Zero, out c) == 0) _cntTz01 = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.TZ00)\Temperature", IntPtr.Zero, out c) == 0) _cntTz00 = c;
            if (PdhAddEnglishCounterW(_pdhQuery, @"\Thermal Zone Information(\_TZ.THRM)\Temperature", IntPtr.Zero, out c) == 0) _cntThrm = c;
            if (_cntApu != IntPtr.Zero || _cntPkg != IntPtr.Zero || _cntTotal != IntPtr.Zero || _cntTzWild != IntPtr.Zero || _cntTz01 != IntPtr.Zero || _cntTz00 != IntPtr.Zero || _cntThrm != IntPtr.Zero) {
                PdhCollectQueryData(_pdhQuery);
            }
        } catch { }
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
        uint t;
        PDH_FMT_COUNTERVALUE v;
        if (PdhGetFormattedCounterValue(cnt, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) {
            double c = v.doubleValue - 273.15;
            if (c > 5.0 && c < 130.0) return c;
        }
        return -1.0;
    }

    private void FindNvidiaDevNode() {
        try {
            const string displayClass = "{4d36e968-e325-11ce-bfc1-08002be10318}";
            uint len;
            if (CM_Get_Device_ID_List_SizeW(out len, displayClass, 0x00000200) != 0 || len == 0) return;
            char[] buf = new char[len];
            if (CM_Get_Device_ID_ListW(displayClass, buf, len, 0x00000200) != 0) return;
            string[] ids = new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string id in ids) {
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
        uint pType;
        uint sz = (uint)_pnpBuf.Length;
        if (CM_Get_DevNode_PropertyW(_nvDevInst, ref DEVPKEY_Device_PowerData, out pType, _pnpBuf, ref sz, 0) != 0) return -1;
        if (sz < 8) return -1;
        return (int)BitConverter.ToUInt32(_pnpBuf, 4);
    }

    private void ShutdownNvml() {
        if (_nvmlInited && _nvmlShutdown != null) {
            try { _nvmlShutdown(); } catch { }
        }
        _nvmlInited = false;
        _nvmlDev = IntPtr.Zero;
        _cachedDgpuUtil = 0;
        _cachedDgpuTemp = 0;
        _lastNvmlAuxMs = -1000L;
    }

    private void InitNvmlIfAwake() {
        if (_nvmlInited || _nvmlUnavailable) return;
        if (_hasNvDevInst) {
            int ps = GetNvidiaPowerState();
            if (ps > 1) return; // D1/D2/D3 asleep -> never wake Optimus dGPU
        }
        try {
            if (_nvmlMod == IntPtr.Zero) {
                _nvmlMod = LoadLibraryW("nvml.dll");
                if (_nvmlMod == IntPtr.Zero) {
                    _nvmlUnavailable = true;
                    return;
                }
            }
            IntPtr pInit = GetProcAddress(_nvmlMod, "nvmlInit_v2");
            IntPtr pShut = GetProcAddress(_nvmlMod, "nvmlShutdown");
            IntPtr pHnd  = GetProcAddress(_nvmlMod, "nvmlDeviceGetHandleByIndex_v2");
            IntPtr pPwr  = GetProcAddress(_nvmlMod, "nvmlDeviceGetPowerUsage");
            IntPtr pUtil = GetProcAddress(_nvmlMod, "nvmlDeviceGetUtilizationRates");
            IntPtr pTemp = GetProcAddress(_nvmlMod, "nvmlDeviceGetTemperature");
            if (pInit == IntPtr.Zero || pHnd == IntPtr.Zero || pPwr == IntPtr.Zero) {
                _nvmlUnavailable = true;
                return;
            }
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
        if (!_hasCpuBase) {
            _prevIdle = idle; _prevKernel = kern; _prevUser = user; _hasCpuBase = true;
            return 0.0;
        }
        ulong dIdle = idle - _prevIdle;
        ulong dTot  = (kern - _prevKernel) + (user - _prevUser);
        _prevIdle = idle; _prevKernel = kern; _prevUser = user;
        if (dTot == 0) return 0.0;
        double busy = (double)(dTot - dIdle) * 100.0 / (double)dTot;
        return Math.Max(0.0, Math.Min(100.0, busy));
    }

    public PowerTelemetrySample Sample() {
        PowerTelemetrySample s = new PowerTelemetrySample();
        s.ApuWatts = -1.0;
        s.CpuPkgWatts = -1.0;
        s.CpuTempC = -1.0;
        s.BatteryPercent = -1;

        bool hasAnyEnergy = (_cntApu != IntPtr.Zero || _cntPkg != IntPtr.Zero || _cntTotal != IntPtr.Zero);
        bool hasAnyPdh    = hasAnyEnergy || _cntTzWild != IntPtr.Zero || _cntTz01 != IntPtr.Zero || _cntTz00 != IntPtr.Zero || _cntThrm != IntPtr.Zero;
        if (_pdhQuery != IntPtr.Zero && hasAnyPdh) {
            long nowMs = _pdhSw.ElapsedMilliseconds;
            if ((nowMs - _lastPdhMs) >= 350) {
                _lastPdhMs = nowMs;
                if (PdhCollectQueryData(_pdhQuery) == 0) {
                    uint t;
                    PDH_FMT_COUNTERVALUE v;
                    double rawApu = -1.0;
                    double rawPkg = -1.0;
                    double rawTot = -1.0;
                    if (_cntApu != IntPtr.Zero && PdhGetFormattedCounterValue(_cntApu, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) {
                        rawApu = v.doubleValue / 1000.0;
                    }
                    if (_cntPkg != IntPtr.Zero && PdhGetFormattedCounterValue(_cntPkg, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) {
                        rawPkg = v.doubleValue / 1000.0;
                    }
                    if (_cntTotal != IntPtr.Zero && PdhGetFormattedCounterValue(_cntTotal, PDH_FMT_DOUBLE, out t, out v) == 0 && (v.CStatus == 0 || v.CStatus == 1)) {
                        rawTot = v.doubleValue / 1000.0;
                    }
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
                    if (tc > 0.0) { _cachedCpuTempC = tc; _cachedCpuTempZone = tzZone; }
                }
            }
            s.ApuWatts = _cachedApuW;
            s.CpuPkgWatts = (_cachedPkgW >= 0.0) ? _cachedPkgW : _cachedTotalW;
            if (_cachedCpuTempC > 0.0) { s.CpuTempC = _cachedCpuTempC; s.HasCpuTemp = true; s.CpuTempSource = _cachedCpuTempZone; }
        }
        s.HasEnergyMeter = HasEnergyMeter;
        double maxCpuW = Math.Max(s.ApuWatts, s.CpuPkgWatts);
        s.SocWatts = (maxCpuW > 0.05) ? maxCpuW : ((_cachedTotalW > 0.05) ? _cachedTotalW : 0.0);

        int nvPs = GetNvidiaPowerState();
        if (nvPs > 1) {
            // dGPU asleep in D3 -> ensure NVML is released so Optimus stays asleep
            if (_nvmlInited) ShutdownNvml();
            s.DgpuAwake = false;
            s.DgpuWatts = 0.0;
        } else {
            s.DgpuAwake = (_hasNvDevInst && nvPs == 1) || _nvmlInited;
            if (!_nvmlInited && !_nvmlUnavailable) InitNvmlIfAwake();
            if (_nvmlInited) {
                uint mw;
                int r = _nvmlGetPower(_nvmlDev, out mw);
                if (r == 0) {
                    s.DgpuWatts = mw / 1000.0;
                    s.DgpuAwake = true;
                } else {
                    // Driver reset or GPU entered sleep -> re-init lazily next time awake
                    ShutdownNvml();
                }
                if (_nvmlInited && (_nvmlGetUtil != null || _nvmlGetTemp != null)) {
                    long auxNowMs = _pdhSw.ElapsedMilliseconds;
                    if ((auxNowMs - _lastNvmlAuxMs) >= 500) {
                        _lastNvmlAuxMs = auxNowMs;
                        if (_nvmlGetUtil != null) {
                            NvmlUtilization u;
                            if (_nvmlGetUtil(_nvmlDev, out u) == 0) _cachedDgpuUtil = (int)u.gpu;
                        }
                        if (_nvmlGetTemp != null) {
                            uint tc;
                            if (_nvmlGetTemp(_nvmlDev, 0, out tc) == 0) _cachedDgpuTemp = (int)tc;
                        }
                    }
                    s.DgpuUtilPct = _cachedDgpuUtil;
                    s.DgpuTempC = _cachedDgpuTemp;
                }
            }
        }
        s.HasNvml = _nvmlInited;

        SYSTEM_BATTERY_STATE bs;
        uint st = CallNtPowerInformation(5, IntPtr.Zero, 0, out bs, (uint)Marshal.SizeOf(typeof(SYSTEM_BATTERY_STATE)));
        if (st == 0) {
            s.AcOnline = bs.AcOnLine;
            bool rateKnown = (bs.Rate != unchecked((int)0x80000000));
            double rateW = rateKnown ? (bs.Rate / 1000.0) : 0.0;
            s.BatteryRateWatts = rateW;
            // NOTE: On some Acer EC/ACPI builds, SYSTEM_BATTERY_STATE reports BOTH Charging=1 AND Discharging=1
            // while actively charging with a positive Rate (+mW). Only treat as truly discharging when Rate < 0
            // (or when Discharging=1 AND Charging=0 AND Rate <= 0).
            bool trulyCharging    = (rateKnown && rateW > 0.05) || (bs.Charging && (!rateKnown || rateW >= 0.0));
            bool trulyDischarging = (rateKnown && rateW < -0.05) || (bs.Discharging && !bs.Charging && (!rateKnown || rateW <= 0.0));
            s.BatteryCharging    = trulyCharging;
            s.BatteryDischarging = trulyDischarging;
            s.ChargeWatts        = (trulyCharging && rateW > 0.0) ? rateW : 0.0;
            s.DischargeWatts     = (trulyDischarging && rateW < 0.0) ? Math.Abs(rateW) : 0.0;
            s.RemainingCapacityMwh = bs.RemainingCapacity;
            s.MaxCapacityMwh       = bs.MaxCapacity;
            if (bs.MaxCapacity > 0) {
                int pct = (int)Math.Round(((double)bs.RemainingCapacity * 100.0) / (double)bs.MaxCapacity);
                s.BatteryPercent = Math.Max(0, Math.Min(100, pct));
            }
        }

        s.CpuPercent = SampleCpuPercent();
        s.MeasuredWatts = s.SocWatts + s.DgpuWatts + s.ChargeWatts;
        // Calibrated Est. Total DC: base 15 W platform (display/RAM/SSD/chipset) + 6% load-scaled VRM/fan overhead above 60 W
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

public sealed class SmbusIinEcBridgeV7 : IDisposable {
    [DllImport(@"$libPath", EntryPoint="pawnio_open_win32", CallingConvention=CallingConvention.StdCall)]
    private static extern int PawnOpen(out IntPtr handle);
    [DllImport(@"$libPath", EntryPoint="pawnio_load_win32", CallingConvention=CallingConvention.StdCall)]
    private static extern int PawnLoad(IntPtr handle, byte[] blob, UIntPtr size);
    [DllImport(@"$libPath", EntryPoint="pawnio_execute_win32", CallingConvention=CallingConvention.StdCall, CharSet=CharSet.Ansi)]
    private static extern int PawnExecute(IntPtr handle, string name,
        ulong[] inBuf, UIntPtr inSize, ulong[] outBuf, UIntPtr outSize, out UIntPtr retSize);
    [DllImport(@"$libPath", EntryPoint="pawnio_close_win32", CallingConvention=CallingConvention.StdCall)]
    private static extern int PawnClose(IntPtr handle);

    [StructLayout(LayoutKind.Sequential)]
    public struct PowerSnapshot {
        public int ACLineStatus;
        public byte BatteryFlag;
        public byte BatteryPercent;
        public bool IsCharging;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_POWER_STATUS {
        public byte ACLineStatus;
        public byte BatteryFlag;
        public byte BatteryLifePercent;
        public byte SystemStatusFlag;
        public int BatteryLifeTime;
        public int BatteryFullLifeTime;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS status);

    private static readonly byte[] ReadAddrs      = new byte[] { 0x64, 0x65, 0x61, 0x62, 0x63, 0x88, 0x84, 0x60 };
    private static readonly byte[] WriteAddrs     = new byte[] { 0x61, 0x62, 0x63, 0x88, 0x84, 0x64, 0x65, 0x60 };
    private static readonly byte[] SmReadTail     = new byte[] { 0x62, 0x63, 0x64, 0x65 };
    private static readonly byte[] SmWriteTail    = new byte[] { 0x62, 0x63 };

    // Bits in EC status port 0x66 indicating OS/ACPI.sys or NitroSense WMI owns the EC:
    // 0x01=OBF, 0x02=IBF, 0x10=BURST, 0x20=SCI_EVT
    private const byte EcBusyMask = 0x33;

    private IntPtr _h = IntPtr.Zero;
    private readonly ulong[] _in1 = new ulong[1];
    private readonly ulong[] _in2 = new ulong[2];
    private readonly ulong[] _out1 = new ulong[1];
    private readonly UIntPtr _sz1 = new UIntPtr(1);
    private readonly UIntPtr _sz2 = new UIntPtr(2);
    private readonly byte[] _buf4 = new byte[4];
    private readonly byte[] _readVals  = new byte[8];
    private readonly byte[] _writeVals = new byte[8];

    public byte LastStatus { get; private set; }
    public bool IsOpen { get { return _h != IntPtr.Zero; } }

    public static int GetAcLineStatus() {
        SYSTEM_POWER_STATUS s;
        if (!GetSystemPowerStatus(out s)) return -1;
        return (int)s.ACLineStatus;
    }

    public static PowerSnapshot GetPowerSnapshot() {
        PowerSnapshot snap = new PowerSnapshot();
        SYSTEM_POWER_STATUS s;
        if (!GetSystemPowerStatus(out s)) {
            snap.ACLineStatus = -1;
            snap.BatteryFlag = 0xFF;
            snap.BatteryPercent = 0xFF;
            snap.IsCharging = false;
            return snap;
        }
        snap.ACLineStatus = (int)s.ACLineStatus;
        snap.BatteryFlag = s.BatteryFlag;
        snap.BatteryPercent = s.BatteryLifePercent;
        snap.IsCharging = (s.BatteryFlag != 0xFF) && ((s.BatteryFlag & 0x08) != 0);
        return snap;
    }

    public void OpenAndLoad(byte[] blob) {
        if (blob == null || blob.Length < 64) {
            throw new ArgumentException("LpcACPIEC.bin blob is null or too small.");
        }
        Dispose();
        IntPtr h;
        int hr = PawnOpen(out h);
        if (hr < 0 || h == IntPtr.Zero) {
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "pawnio_open_win32 failed: 0x{0:X8}", hr));
        }
        _h = h;
        hr = PawnLoad(_h, blob, new UIntPtr((ulong)blob.Length));
        if (hr < 0) {
            Dispose();
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "pawnio_load_win32 failed: 0x{0:X8}", hr));
        }
    }

    public void Dispose() {
        if (_h != IntPtr.Zero) {
            try { PawnClose(_h); } catch { }
            _h = IntPtr.Zero;
        }
    }

    private void EnsureHandle() {
        if (_h == IntPtr.Zero) {
            throw new InvalidOperationException("PawnIO handle is not open.");
        }
    }

    private byte ReadPort(ushort port) {
        EnsureHandle();
        _in1[0] = port;
        UIntPtr ret;
        int hr = PawnExecute(_h, "ioctl_pio_read", _in1, _sz1, _out1, _sz1, out ret);
        if (hr < 0) throw new Exception(string.Format(CultureInfo.InvariantCulture, "ioctl_pio_read(0x{0:X2}) failed: 0x{1:X8}", port, hr));
        return (byte)_out1[0];
    }

    private void WritePort(ushort port, byte val) {
        EnsureHandle();
        _in2[0] = port; _in2[1] = val;
        UIntPtr ret;
        int hr = PawnExecute(_h, "ioctl_pio_write", _in2, _sz2, _out1, UIntPtr.Zero, out ret);
        if (hr < 0) throw new Exception(string.Format(CultureInfo.InvariantCulture, "ioctl_pio_write(0x{0:X2},0x{1:X2}) failed: 0x{2:X8}", port, val, hr));
    }

    private bool WaitIbfClear(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            if (i > 0) Thread.SpinWait(64);
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x02) == 0) return true;
        }
        return false;
    }

    private bool WaitObfSet(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            if (i > 0) Thread.SpinWait(64);
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x01) != 0) return true;
        }
        return false;
    }

    // Politely wait until ACPI.sys / NitroSense is NOT actively using EC ports 0x62/0x66.
    // NEVER steals OBF data from 0x62.
    private void WaitEcPortQuiet(int maxWaitMs) {
        Stopwatch sw = Stopwatch.StartNew();
        while (true) {
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & EcBusyMask) == 0) {
                Thread.SpinWait(128);
                byte s2 = ReadPort(0x66);
                LastStatus = s2;
                if ((s2 & EcBusyMask) == 0) return;
            }
            if (sw.ElapsedMilliseconds >= maxWaitMs) {
                throw new EcBusyForOsException(LastStatus);
            }
            Thread.Sleep(2);
        }
    }

    private bool BeginBurst() {
        // Re-verify port 0x66 is still quiet right before sending 0x82 (never collide with ACPI.sys/SCI_EVT)
        byte pre = ReadPort(0x66);
        LastStatus = pre;
        if ((pre & EcBusyMask) != 0) return false;
        WritePort(0x66, 0x82);
        if (WaitObfSet(120)) ReadPort(0x62);
        return true;
    }

    private void ExitBurstSafe() {
        try {
            if (_h != IntPtr.Zero && WaitIbfClear(200)) {
                WritePort(0x66, 0x83);
                WaitIbfClear(200);
            }
        } catch { }
    }

    private bool ReadByteInBurst(byte addr, out byte val) {
        val = 0;
        if (!WaitIbfClear(150)) return false;
        WritePort(0x66, 0x80);
        if (!WaitIbfClear(150)) return false;
        WritePort(0x62, addr);
        if (!WaitObfSet(250)) return false;
        val = ReadPort(0x62);
        return true;
    }

    private bool WriteByteInBurst(byte addr, byte val) {
        if (!WaitIbfClear(150)) return false;
        WritePort(0x66, 0x81);
        if (!WaitIbfClear(150)) return false;
        WritePort(0x62, addr);
        if (!WaitIbfClear(150)) return false;
        WritePort(0x62, val);
        return true;
    }

    public int ReadEcRam(byte addr) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 4; attempt++) {
                WaitEcPortQuiet(40);
                bool useBurst = (attempt % 2) == 1;
                bool inBurst = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    bool ready = true;
                    if (useBurst) {
                        if (BeginBurst()) { inBurst = true; }
                        else { ready = false; }
                    }
                    byte v;
                    if (ready && ReadByteInBurst(addr, out v)) {
                        return (int)v;
                    }
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                Thread.Sleep(2);
            }
            return -1;
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    // Atomic Burst #1: checks SMPR(0x60) == 0x00 AND writes all 8 SMBus mailbox bytes in ONE burst.
    // Cuts burst count in half and prevents another caller from grabbing SMPR between check and write.
    private void SubmitSmbusCommandAtomic(byte[] addrs, byte[] vals) {
        Stopwatch sw = Stopwatch.StartNew();
        ThreadPriority prev = Thread.CurrentThread.Priority;
        byte lastPr = 0xFF;
        try {
            while (sw.ElapsedMilliseconds < 250) {
                WaitEcPortQuiet(40);
                bool inBurst = false;
                bool submitted = false;
                bool smprBusy = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    if (BeginBurst()) {
                        inBurst = true;
                        byte pr;
                        if (ReadByteInBurst(0x60, out pr)) {
                            lastPr = pr;
                            if (pr != 0x00) {
                                smprBusy = true;
                            } else {
                                bool ok = true;
                                for (int k = 0; k < addrs.Length; k++) {
                                    if (!WriteByteInBurst(addrs[k], vals[k])) { ok = false; break; }
                                }
                                WaitIbfClear(150);
                                submitted = ok;
                            }
                        }
                    }
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                if (submitted) return;
                Thread.Sleep(smprBusy ? 4 : 2);
            }
        } finally { Thread.CurrentThread.Priority = prev; }

        throw new Exception(string.Format(CultureInfo.InvariantCulture, "EC SMBus SMPR (0x60) stayed busy or write failed: lastSMPR=0x{0:X2}, lastStatus=0x{1:X2}", lastPr, LastStatus));
    }

    // Atomic Burst #2: checks SMPR(0x60)==0x00 & SMST(0x61), and when done (0x80) immediately reads
    // tail bytes (echo + data) in the SAME burst!
    private byte WaitAndReadSmbusResultAtomic(byte[] tailAddrs, byte[] tailDest, out bool gotTail) {
        gotTail = false;
        // Wait 4 ms for the 100 kHz SMBus wire transaction to finish so 99% of calls finish in 1 poll (2 bursts total)
        Thread.Sleep(4);
        Stopwatch sw = Stopwatch.StartNew();
        ThreadPriority prev = Thread.CurrentThread.Priority;
        byte lastPr = 0xFF;
        byte lastSt = 0x00;
        try {
            while (sw.ElapsedMilliseconds < 350) {
                WaitEcPortQuiet(40);
                bool inBurst = false;
                bool done = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    if (BeginBurst()) {
                        inBurst = true;
                        byte pr, st;
                        if (ReadByteInBurst(0x60, out pr) && ReadByteInBurst(0x61, out st)) {
                            lastPr = pr;
                            lastSt = st;
                            if (pr == 0x00 && (st & 0xDF) != 0) {
                                done = true;
                                if (st == 0x80 && tailAddrs != null && tailDest != null) {
                                    bool ok = true;
                                    for (int k = 0; k < tailAddrs.Length; k++) {
                                        if (!ReadByteInBurst(tailAddrs[k], out tailDest[k])) { ok = false; break; }
                                    }
                                    gotTail = ok;
                                }
                            }
                        }
                    }
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                if (done) return lastSt;
                Thread.Sleep(3);
            }
        } finally { Thread.CurrentThread.Priority = prev; }

        throw new Exception(string.Format(CultureInfo.InvariantCulture, "EC SMBus timed out: SMPR(0x60)=0x{0:X2}, SMST(0x61)=0x{1:X2}", lastPr, lastSt));
    }

    private static void CheckEcho(byte echoSlave, byte echoReg, byte slave, byte regCmd, string opName) {
        if ((echoSlave != 0x00 && echoSlave != slave) || (echoReg != 0x00 && echoReg != regCmd)) {
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "SMBus {0} mailbox contention: expected slave=0x{1:X2}/reg=0x{2:X2}, observed slave=0x{3:X2}/reg=0x{4:X2}", opName, slave, regCmd, echoSlave, echoReg));
        }
    }

    public ushort ReadSmbusWord(byte ch, byte slave, byte regCmd) {
        _readVals[0] = 0x00; _readVals[1] = 0x00; _readVals[2] = 0x00;
        _readVals[3] = slave; _readVals[4] = regCmd; _readVals[5] = ch;
        _readVals[6] = 0x02; _readVals[7] = 0x09;
        SubmitSmbusCommandAtomic(ReadAddrs, _readVals);
        bool gotTail;
        byte st = WaitAndReadSmbusResultAtomic(SmReadTail, _buf4, out gotTail);
        if (st != 0x80) {
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "SMBus ReadWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2})", st, ch, slave, regCmd));
        }
        if (!gotTail) {
            throw new Exception("Timeout reading SMBus response mailbox (0x62..0x65).");
        }
        CheckEcho(_buf4[0], _buf4[1], slave, regCmd, "ReadWord");
        return (ushort)(((int)_buf4[3] << 8) | (int)_buf4[2]);
    }

    public void WriteSmbusWord(byte ch, byte slave, byte regCmd, ushort wordVal) {
        byte lo = (byte)(wordVal & 0xFF);
        byte hi = (byte)((wordVal >> 8) & 0xFF);
        _writeVals[0] = 0x00; _writeVals[1] = slave; _writeVals[2] = regCmd;
        _writeVals[3] = ch;   _writeVals[4] = 0x02;  _writeVals[5] = lo;
        _writeVals[6] = hi;   _writeVals[7] = 0x08;
        SubmitSmbusCommandAtomic(WriteAddrs, _writeVals);
        bool gotTail;
        byte st = WaitAndReadSmbusResultAtomic(SmWriteTail, _buf4, out gotTail);
        if (st != 0x80) {
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "SMBus WriteWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2}, val=0x{4:X4})", st, ch, slave, regCmd, wordVal));
        }
        if (gotTail) {
            CheckEcho(_buf4[0], _buf4[1], slave, regCmd, "WriteWord");
        }
    }
}
"@
    Add-Type -TypeDefinition $cs
}

$ecMutex     = New-SharedMutex -Name "Global\Access_EC"
$bridge      = New-Object SmbusIinEcBridgeV7
$telemetry   = New-Object SystemPowerTelemetryV1
$eventShield = if (-not $DiagnosticOnly) { New-Object SystemEventShieldV1 } else { $null }

$script:LastPublishedStateKey = ""
function Publish-DaemonState {
    param(
        [string]$StateName,
        [string]$Detail = "",
        [int]$PhaseQuietMs = 0,
        [int]$Reapplies = 0,
        [int]$SmartWakes = 0,
        [int]$ShieldPauses = 0,
        [bool]$PawnIoOpen = $false,
        [string]$Pace = "",
        [int]$ActivePollMs = 150
    )
    if ($DiagnosticOnly) { return }
    $reapplyBucket = [int][Math]::Floor($Reapplies / 5)
    $key = "$StateName|$Detail|$($cfg.Profile)|$($cfg.Mode)|$Pace|$ActivePollMs|$PhaseQuietMs|$PawnIoOpen|$reapplyBucket|$SmartWakes|$ShieldPauses"
    if ($key -eq $script:LastPublishedStateKey) { return }
    $tmpState = $StateFile + ".tmp"
    $moved = $false
    try {
        $obj = [ordered]@{
            Version      = $ScriptVersion
            Pid          = $PID
            State        = $StateName
            Detail       = $Detail
            Profile      = $cfg.Profile
            Mode         = $cfg.Mode
            Pace         = $Pace
            ActivePollMs = $ActivePollMs
            PhaseQuietMs = $PhaseQuietMs
            PawnIoOpen   = $PawnIoOpen
            Reapplies    = $Reapplies
            SmartWakes   = $SmartWakes
            ShieldPauses = $ShieldPauses
            UpdatedUtc   = [DateTime]::UtcNow.ToString("o")
        }
        $json = $obj | ConvertTo-Json -Compress
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmpState, $json, $utf8NoBom)
        for ($mvTry = 1; $mvTry -le 2; $mvTry++) {
            try {
                Move-Item -Path $tmpState -Destination $StateFile -Force -ErrorAction Stop
                $moved = $true
                break
            } catch {
                if ($mvTry -lt 2) { Start-Sleep -Milliseconds 25 }
            }
        }
        if ($moved) {
            $script:LastPublishedStateKey = $key
        }
    } catch { } finally {
        if ((-not $moved) -and (Test-Path $tmpState)) {
            Remove-Item -Path $tmpState -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-EffectiveDcWatts {
    param([PowerTelemetrySample]$Sample)
    # Unified Total-DC estimator (compared directly against the ~127.3 W stock EC cap 0x0CC0):
    #   - Full sensors (HasEnergyMeter): real APU/CPU RAPL + dGPU + Battery Charge + 15 W platform overhead
    #   - No Energy Meter fallback     : conservative (CpuPercent * 0.80 W/%) + dGPU + Battery Charge + 15 W
    if ($Sample.HasEnergyMeter) {
        return $Sample.EstimatedDcWatts
    }
    return (($Sample.CpuPercent * 0.80) + $Sample.DgpuWatts + $Sample.ChargeWatts + 15.0)
}

function Test-SmartDemandInstantWake {
    param(
        [PowerTelemetrySample]$Sample,
        [hashtable]$Config,
        [double]$PrevEffectiveDc = -1.0
    )
    # Tier 1 (0 ms debounce): Instant wake on ANY real battery drain OR Est. DC approaching stock ~127 W cap
    # Note: Sleep / Modern Standby is already paused by EventShield.IsPaused(); real heavy workloads with the
    # screen timed-out (e.g. rendering/AFK) still deserve zero-drain protection.
    if ($Sample.BatteryDischarging -or ($Sample.DischargeWatts -ge 0.15)) { return $true }

    # If dGPU is awake in D0 but NVML is broken/unavailable, we can't see dGPU watts -> use safe conservative gate
    if ($Sample.DgpuAwake -and (-not $Sample.HasNvml)) {
        if ($Sample.HasEnergyMeter -and ($Sample.SocWatts -ge 55.0 -or $Sample.EstimatedDcWatts -ge 85.0)) { return $true }
        return $false
    }

    $effDc = Get-EffectiveDcWatts -Sample $Sample
    $instantDc = [Math]::Min(122.0, $Config.WakeDcWatts + 10.0)
    if ($effDc -ge $instantDc) { return $true }

    # Predictive fast-ramp gate: if Est. DC is already >= (WakeDcWatts - 6 W) AND jumped >= +15 W in 1 tick, wake immediately!
    if ($PrevEffectiveDc -ge 0.0) {
        $rampFloor = [Math]::Max(80.0, $Config.WakeDcWatts - 6.0)
        if (($effDc -ge $rampFloor) -and (($effDc - $PrevEffectiveDc) -ge 15.0)) { return $true }
    }
    return $false
}

function Test-ThermalAggressiveZone {
    param([PowerTelemetrySample]$Sample)
    if ($Sample.HasNvml -and $Sample.DgpuAwake -and $Sample.DgpuTempC -ge 80) { return $true }
    if ($Sample.HasCpuTemp -and $Sample.CpuTempC -ge 84.0) { return $true }
    return $false
}

function Test-ThermalVeryHotZone {
    param([PowerTelemetrySample]$Sample)
    if ($Sample.HasNvml -and $Sample.DgpuAwake -and $Sample.DgpuTempC -ge 84) { return $true }
    if ($Sample.HasCpuTemp -and $Sample.CpuTempC -ge 88.0) { return $true }
    return $false
}

function Test-ActiveLoadPace {
    param(
        [PowerTelemetrySample]$Sample,
        [double]$PrevEffectiveDc = -1.0
    )
    if ($Sample.BatteryDischarging -or ($Sample.DischargeWatts -ge 0.10)) { return $true }
    if (Test-ThermalAggressiveZone -Sample $Sample) { return $true }
    if ($Sample.HasNvml -and $Sample.DgpuAwake -and $Sample.DgpuTempC -ge 75) { return $true }
    if ($Sample.DgpuAwake -and $Sample.HasNvml -and $Sample.DgpuWatts -ge 28.0) { return $true }
    if ($Sample.DgpuAwake -and (-not $Sample.HasNvml)) {
        if ($Sample.HasEnergyMeter -and $Sample.EstimatedDcWatts -ge 60.0) { return $true }
        if ((-not $Sample.HasEnergyMeter) -and $Sample.CpuPercent -ge 40.0) { return $true }
    }
    $effDc = Get-EffectiveDcWatts -Sample $Sample
    if ($effDc -ge 78.0) { return $true }
    if (($PrevEffectiveDc -ge 0.0) -and ($effDc -ge 68.0) -and (($effDc - $PrevEffectiveDc) -ge 20.0)) { return $true }
    return $false
}

function Get-ActiveQuietTargetMs {
    param(
        [bool]$PhaseSynced,
        [int]$LoadQuietMs,
        [int]$IdleQuietMs,
        [bool]$IsLoadPace,
        [bool]$HotEc,
        [bool]$VeryHotEc
    )
    if (-not $PhaseSynced) { return 0 }
    if ($VeryHotEc) { return [Math]::Min($LoadQuietMs, 1200) }
    if ($HotEc) { return [Math]::Min($LoadQuietMs, 2000) }
    if ($IsLoadPace) { return $LoadQuietMs }
    return $IdleQuietMs
}

function Get-ActivePaceInfo {
    param(
        [bool]$IsLoadPace,
        [bool]$HotEc,
        [hashtable]$Config
    )
    $tag  = if ($HotEc) { "Thermal" } elseif ($IsLoadPace) { "Load" } else { "Idle" }
    $poll = if ($IsLoadPace) { $Config.PollIntervalMs } else { $Config.IdlePollIntervalMs }
    return @{ Tag = $tag; PollMs = $poll; Detail = "Enforcing $($Config.Profile) [$tag ${poll}ms]" }
}

function Get-PhaseCalibrationBaselineMs {
    param(
        [System.Collections.Generic.List[int]]$Intervals,
        [bool]$UseStrictMin = $false
    )
    if ($null -eq $Intervals -or $Intervals.Count -lt 2) { return 0 }
    $min1 = [int]::MaxValue
    $min2 = [int]::MaxValue
    foreach ($iv in $Intervals) {
        if ($iv -lt $min1) {
            $min2 = $min1
            $min1 = $iv
        } elseif ($iv -lt $min2) {
            $min2 = $iv
        }
    }
    if ($UseStrictMin -or $Intervals.Count -lt 4) { return $min1 }
    return $min2
}

function Test-SmartDemandSustainedWake {
    param([PowerTelemetrySample]$Sample, [hashtable]$Config)
    # Tier 2 (2 consecutive samples = 400 ms debounce): Total-DC gate + mid-load 3D & Intel HX light-GPU guard
    if ($Sample.DgpuAwake -and (-not $Sample.HasNvml)) {
        if ($Sample.HasEnergyMeter -and ($Sample.SocWatts -ge 45.0 -or $Sample.EstimatedDcWatts -ge 75.0)) { return $true }
        return $false
    }

    $effDc = Get-EffectiveDcWatts -Sample $Sample
    if ($effDc -ge $Config.WakeDcWatts) { return $true }
    if ($Sample.DgpuAwake -and $Sample.HasNvml -and $Sample.DgpuWatts -ge 28.0 -and $effDc -ge 74.0) { return $true }
    if ($Sample.DgpuAwake -and $Sample.HasNvml -and $Sample.DgpuWatts -ge 18.0 -and $effDc -ge 92.0) { return $true }
    return $false
}

function Test-SmartDemandWake {
    param([PowerTelemetrySample]$Sample, [hashtable]$Config)
    if (Test-SmartDemandInstantWake -Sample $Sample -Config $Config) { return $true }
    if (Test-SmartDemandSustainedWake -Sample $Sample -Config $Config) { return $true }
    if ($Sample.DgpuAwake -and (-not $Sample.HasNvml) -and (-not $Sample.HasEnergyMeter) -and (-not (($null -ne $eventShield) -and $Config.EventShieldEnabled -and $eventShield.IsDisplayOff)) -and ($Sample.CpuPercent -ge 50.0)) { return $true }
    return $false
}

function Test-SmartDemandHold {
    param([PowerTelemetrySample]$Sample, [hashtable]$Config)
    # Hysteresis release gate (WakeDcWatts - 12 W, default 90 W DC) to avoid flapping during brief scene dips
    if ($Sample.BatteryDischarging -or ($Sample.DischargeWatts -ge 0.10)) { return $true }

    if ($Sample.DgpuAwake -and (-not $Sample.HasNvml)) {
        if ($Sample.HasEnergyMeter -and ($Sample.SocWatts -ge 35.0 -or $Sample.EstimatedDcWatts -ge 65.0)) { return $true }
        if ((-not $Sample.HasEnergyMeter) -and (-not (($null -ne $eventShield) -and $Config.EventShieldEnabled -and $eventShield.IsDisplayOff)) -and ($Sample.CpuPercent -ge 40.0)) { return $true }
        return $false
    }

    $effDc = Get-EffectiveDcWatts -Sample $Sample
    $holdDc = [Math]::Max(60.0, $Config.WakeDcWatts - 12.0)
    if ($effDc -ge $holdDc) { return $true }
    if ($Sample.DgpuAwake -and $Sample.HasNvml -and $Sample.DgpuWatts -ge 25.0 -and $effDc -ge 68.0) { return $true }
    if ($Sample.DgpuAwake -and $Sample.HasNvml -and $Sample.DgpuWatts -ge 16.0 -and $effDc -ge 84.0) { return $true }
    return $false
}

function Get-EffectiveCooldownMs {
    param([PowerTelemetrySample]$Sample, [hashtable]$Config)
    $baseMs = $Config.IdleCooldownSec * 1000
    # Adaptive in-game grace: while a 3D workload is still actively rendering in a menu/cutscene
    # (dGPU >= 25W AND EffDC >= 65W; safely above high-refresh/4K external-display desktop idle), extend cooldown to 20s.
    # Closing the game (dGPU < 25W or EffDC < 65W) still drops to EcoStandby in 5s flat!
    $effDc = Get-EffectiveDcWatts -Sample $Sample
    if ($Sample.DgpuAwake -and $Sample.DgpuWatts -ge 25.0 -and $effDc -ge 65.0) {
        return [Math]::Max($baseMs, 20000)
    }
    return $baseMs
}

function New-StatsBucket {
    return @{ Count = 0; Min = [double]::PositiveInfinity; Max = [double]::NegativeInfinity; Sum = 0.0; PeakUtc = "" }
}

function Add-StatsVal {
    param([hashtable]$Bucket, [double]$Val, [string]$NowUtc = "")
    $Bucket.Count++
    if ($Val -lt $Bucket.Min) { $Bucket.Min = $Val }
    if ($Val -gt $Bucket.Max) {
        $Bucket.Max = $Val
        if ($NowUtc) { $Bucket.PeakUtc = $NowUtc }
    }
    $Bucket.Sum += $Val
}

function Convert-StatsBucket {
    param([hashtable]$Bucket)
    if ($Bucket.Count -le 0) {
        return [ordered]@{ Samples = 0; Min = $null; Avg = $null; Max = $null; PeakUtc = "" }
    }
    return [ordered]@{
        Samples = $Bucket.Count
        Min     = [Math]::Round($Bucket.Min, 2)
        Avg     = [Math]::Round(($Bucket.Sum / $Bucket.Count), 2)
        Max     = [Math]::Round($Bucket.Max, 2)
        PeakUtc = $Bucket.PeakUtc
    }
}

function New-StatsTracker {
    param([PowerTelemetrySample]$InitialSample, [long]$NowMonoMs)
    $nowUtc = [DateTime]::UtcNow.ToString("o")
    $nowLoc = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $initRem = if ($InitialSample.RemainingCapacityMwh -gt 0) { [uint32]$InitialSample.RemainingCapacityMwh } else { [uint32]0 }
    $initPct = if ($InitialSample.BatteryPercent -ge 0) { [int]$InitialSample.BatteryPercent } else { -1 }
    return @{
        StartedUtc         = $nowUtc
        StartedLocal       = $nowLoc
        LastSampleMonoMs   = $NowMonoMs - 1000L
        LastFlushMonoMs    = $NowMonoMs
        LastCsvMonoMs      = $NowMonoMs
        TimeActiveSec      = 0.0
        TimeActiveLoadSec  = 0.0
        TimeActiveIdleSec  = 0.0
        TimeEcoStandbySec  = 0.0
        TimeStandbySec     = 0.0
        TimeEventPausedSec = 0.0
        Apu                = (New-StatsBucket)
        Dgpu               = (New-StatsBucket)
        Silicon            = (New-StatsBucket)
        SysDc              = (New-StatsBucket)
        EstDc              = (New-StatsBucket)
        ActApu             = (New-StatsBucket)
        ActDgpu            = (New-StatsBucket)
        ActSilicon         = (New-StatsBucket)
        ActSysDc           = (New-StatsBucket)
        ActEstDc           = (New-StatsBucket)
        GpuTemp            = (New-StatsBucket)
        CpuTemp            = (New-StatsBucket)
        PeakSiliconLocal   = ""
        PeakSiliconDetail  = ""
        WasAcOnline        = [bool]$InitialSample.AcOnline
        StartBattPct       = $initPct
        MinBattPctAc       = if ($InitialSample.AcOnline) { $initPct } else { -1 }
        CurBattPct         = $initPct
        StartRemMwh        = $initRem
        PeakRemMwhAc       = if ($InitialSample.AcOnline) { $initRem } else { [uint32]0 }
        MinRemMwhAc        = if ($InitialSample.AcOnline) { $initRem } else { [uint32]0 }
        CurRemMwh          = $initRem
        MaxCapMwh          = [uint32]$InitialSample.MaxCapacityMwh
        MaxMwhDropAc       = [uint32]0
        EverDrainedAc      = $false
        PeakDrainW         = 0.0
        DrainEventsCount   = 0
        TotalDrainSec      = 0.0
        MaxChargeW         = 0.0
        LastDrainLogMonoMs = -60000L
        LastLoggedDropMwh  = [uint32]0
        DrainLog           = New-Object System.Collections.ArrayList
        PrevSiliconW       = -1.0
        PrevChargeW        = -1.0
        MinBuf             = @{
            Apu = (New-StatsBucket); Dgpu = (New-StatsBucket); Silicon = (New-StatsBucket)
            SysDc = (New-StatsBucket); EstDc = (New-StatsBucket)
            GpuTemp = (New-StatsBucket); CpuTemp = (New-StatsBucket)
            MaxMwhDrop = [uint32]0
        }
    }
}

function Save-DaemonStats {
    param([hashtable]$Tracker, [string]$CurrentState, [string]$CurrentDetail)
    if ($DiagnosticOnly -or ($null -eq $Tracker)) { return }
    try {
        $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
        $totalSec = [Math]::Max(1.0, $Tracker.TimeActiveSec + $Tracker.TimeEcoStandbySec + $Tracker.TimeStandbySec + $Tracker.TimeEventPausedSec)
        $drainArr = if ($Tracker.DrainLog -and $Tracker.DrainLog.Count -gt 0) { $Tracker.DrainLog.ToArray() } else { @() }
        $obj = [ordered]@{
            Version            = $ScriptVersion
            Pid                = $PID
            Model              = $variantInfo.Model
            Variant            = if ($variantInfo.Variant) { $variantInfo.Variant } else { "UNKNOWN" }
            Profile            = $cfg.Profile
            TargetWord         = ("0x{0:X4}" -f $cfg.TargetWord)
            Mode               = $cfg.Mode
            CurrentState       = $CurrentState
            CurrentDetail      = $CurrentDetail
            StartedUtc         = $Tracker.StartedUtc
            StartedLocal       = $Tracker.StartedLocal
            LastUpdatedUtc     = [DateTime]::UtcNow.ToString("o")
            LastUpdatedLocal   = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            UptimeSec          = [Math]::Round($totalSec, 1)
            TimeActiveSec      = [Math]::Round($Tracker.TimeActiveSec, 1)
            TimeActiveLoadSec  = [Math]::Round($Tracker.TimeActiveLoadSec, 1)
            TimeActiveIdleSec  = [Math]::Round($Tracker.TimeActiveIdleSec, 1)
            TimeEcoStandbySec  = [Math]::Round($Tracker.TimeEcoStandbySec, 1)
            TimeStandbySec     = [Math]::Round($Tracker.TimeStandbySec, 1)
            TimeEventPausedSec = [Math]::Round($Tracker.TimeEventPausedSec, 1)
            PowerOverall       = [ordered]@{
                ApuW     = (Convert-StatsBucket $Tracker.Apu)
                DgpuW    = (Convert-StatsBucket $Tracker.Dgpu)
                SiliconW = (Convert-StatsBucket $Tracker.Silicon)
                SysDcW   = (Convert-StatsBucket $Tracker.SysDc)
                EstDcW   = (Convert-StatsBucket $Tracker.EstDc)
            }
            PowerActive        = [ordered]@{
                ApuW     = (Convert-StatsBucket $Tracker.ActApu)
                DgpuW    = (Convert-StatsBucket $Tracker.ActDgpu)
                SiliconW = (Convert-StatsBucket $Tracker.ActSilicon)
                SysDcW   = (Convert-StatsBucket $Tracker.ActSysDc)
                EstDcW   = (Convert-StatsBucket $Tracker.ActEstDc)
            }
            PeakSiliconLocal   = $Tracker.PeakSiliconLocal
            PeakSiliconDetail  = $Tracker.PeakSiliconDetail
            Temperatures       = [ordered]@{
                GpuTempC = (Convert-StatsBucket $Tracker.GpuTemp)
                CpuTempC = (Convert-StatsBucket $Tracker.CpuTemp)
            }
            Battery            = [ordered]@{
                StartPct       = $Tracker.StartBattPct
                MinPctAc       = $Tracker.MinBattPctAc
                CurPct         = $Tracker.CurBattPct
                StartRemMwh    = $Tracker.StartRemMwh
                PeakRemMwhAc   = $Tracker.PeakRemMwhAc
                MinRemMwhAc    = $Tracker.MinRemMwhAc
                CurRemMwh      = $Tracker.CurRemMwh
                MaxCapMwh      = $Tracker.MaxCapMwh
                MaxMwhDropAc   = $Tracker.MaxMwhDropAc
                EverDrainedAc  = $Tracker.EverDrainedAc
                PeakDrainW     = [Math]::Round($Tracker.PeakDrainW, 2)
                DrainEvents    = $Tracker.DrainEventsCount
                TotalDrainSec  = [Math]::Round($Tracker.TotalDrainSec, 1)
                MaxChargeW     = [Math]::Round($Tracker.MaxChargeW, 2)
                DrainLog       = $drainArr
            }
            Counters           = [ordered]@{
                SmartWakes         = $smartWakeCount
                Reapplies          = $reapplyCount
                PhaseQuietMs       = $(if ($CurrentState -eq "Active" -and $curTargetQuietMs -gt 0) { $curTargetQuietMs } else { $phaseQuietMs })
                ShieldPauses       = $shCount
                RecoveredGlitches  = $recoveredGlitchCount
                WriteVerifyRetries = $writeVerifyRetries
            }
        }
        $json = $obj | ConvertTo-Json -Depth 5
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $tmpStats = $StatsFile + ".tmp"
        [System.IO.File]::WriteAllText($tmpStats, $json, $utf8NoBom)
        Move-Item -Path $tmpStats -Destination $StatsFile -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Add-HistoryCsvRow {
    param([hashtable]$Tracker, [string]$StateLabel, [PowerTelemetrySample]$Sample)
    if ($DiagnosticOnly -or ($null -eq $Tracker)) { return }
    try {
        $mb = $Tracker.MinBuf
        if ($mb.EstDc.Count -le 0) { return }
        if ((Test-Path $HistoryCsvFile) -and ((Get-Item $HistoryCsvFile).Length -gt 524288)) {
            $oldCsv = Join-Path $InstallDir "telemetry_history.old.csv"
            Move-Item -Path $HistoryCsvFile -Destination $oldCsv -Force -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path $HistoryCsvFile)) {
            $hdr = "Timestamp,State,Profile,ApuAvgW,ApuMaxW,DgpuAvgW,DgpuMaxW,SilMaxW,SysDcMaxW,EstDcAvgW,EstDcMaxW,GpuMaxC,CpuMaxC,BattPct,RemMwh,BattRateW,MwhDropAc,Reapplies,ShieldPauses"
            Set-Content -Path $HistoryCsvFile -Value $hdr -Encoding ASCII -Force
        }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $apuAvg = if ($mb.Apu.Count -gt 0)     { $mb.Apu.Sum / $mb.Apu.Count }         else { 0.0 }
        $apuMax = if ($mb.Apu.Count -gt 0)     { $mb.Apu.Max }                         else { 0.0 }
        $gpuAvg = if ($mb.Dgpu.Count -gt 0)    { $mb.Dgpu.Sum / $mb.Dgpu.Count }       else { 0.0 }
        $gpuMax = if ($mb.Dgpu.Count -gt 0)    { $mb.Dgpu.Max }                        else { 0.0 }
        $silMax = if ($mb.Silicon.Count -gt 0) { $mb.Silicon.Max }                     else { 0.0 }
        $sysMax = if ($mb.SysDc.Count -gt 0)   { $mb.SysDc.Max }                       else { 0.0 }
        $dcAvg  = if ($mb.EstDc.Count -gt 0)   { $mb.EstDc.Sum / $mb.EstDc.Count }     else { 0.0 }
        $dcMax  = if ($mb.EstDc.Count -gt 0)   { $mb.EstDc.Max }                       else { 0.0 }
        $gTemp  = if ($mb.GpuTemp.Count -gt 0) { $mb.GpuTemp.Max }                     else { 0.0 }
        $cTemp  = if ($mb.CpuTemp.Count -gt 0) { $mb.CpuTemp.Max }                     else { 0.0 }
        $shCnt  = if ($null -ne $eventShield)  { $eventShield.PauseEventCount }        else { 0 }
        $tsLoc  = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        $row = [string]::Format($inv, "{0},{1},{2},{3:F1},{4:F1},{5:F1},{6:F1},{7:F1},{8:F1},{9:F1},{10:F1},{11:F1},{12:F1},{13},{14},{15:F2},{16},{17},{18}",
            $tsLoc, $StateLabel, $cfg.Profile, $apuAvg, $apuMax, $gpuAvg, $gpuMax, $silMax, $sysMax, $dcAvg, $dcMax,
            $gTemp, $cTemp, $Sample.BatteryPercent, $Sample.RemainingCapacityMwh, $Sample.BatteryRateWatts,
            $mb.MaxMwhDrop, $reapplyCount, $shCnt)
        Add-Content -Path $HistoryCsvFile -Value $row -Encoding ASCII -ErrorAction SilentlyContinue
    } catch { }
    $Tracker.MinBuf = @{
        Apu = (New-StatsBucket); Dgpu = (New-StatsBucket); Silicon = (New-StatsBucket)
        SysDc = (New-StatsBucket); EstDc = (New-StatsBucket)
        GpuTemp = (New-StatsBucket); CpuTemp = (New-StatsBucket)
        MaxMwhDrop = [uint32]0
    }
}

function Update-StatsSample {
    param(
        [hashtable]$Tracker,
        [PowerTelemetrySample]$Sample,
        [string]$StateName,
        [string]$StateDetail = "",
        [long]$NowMonoMs
    )
    if ($DiagnosticOnly -or ($null -eq $Tracker)) { return }
    $elapsedMs = $NowMonoMs - $Tracker.LastSampleMonoMs
    if ($elapsedMs -lt 950) { return }
    $dtSec = [Math]::Min(5.0, [Math]::Max(0.2, ($elapsedMs / 1000.0)))
    $Tracker.LastSampleMonoMs = $NowMonoMs

    switch ($StateName) {
        "Active" {
            $Tracker.TimeActiveSec += $dtSec
            if ($StateDetail -like "*Idle*") { $Tracker.TimeActiveIdleSec += $dtSec }
            else { $Tracker.TimeActiveLoadSec += $dtSec }
        }
        "EcoStandby"  { $Tracker.TimeEcoStandbySec  += $dtSec }
        "EventPaused" { $Tracker.TimeEventPausedSec += $dtSec }
        default       { $Tracker.TimeStandbySec     += $dtSec }
    }

    $nowUtc = [DateTime]::UtcNow.ToString("o")
    $nowLoc = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

    # Apply same DPM stale-charge clamp as -Action Power so Est. DC stats never log fake +42W stale spikes
    $siliconW = $Sample.SocWatts + $Sample.DgpuWatts
    $effChargeW = $Sample.ChargeWatts
    $chargeStale = ($Tracker.PrevSiliconW -ge 0.0 -and $Sample.ChargeWatts -gt 5.0 -and ([Math]::Abs($Sample.ChargeWatts - $Tracker.PrevChargeW) -lt 0.05) -and (($siliconW - $Tracker.PrevSiliconW) -ge 20.0))
    $silOverhead = 15.0 + $(if ($siliconW -gt 60.0) { ($siliconW - 60.0) * 0.06 } else { 0.0 })
    $sysDcW      = $siliconW + $silOverhead
    $capW        = ([double]$cfg.TargetWord * 2.0 * 19.5) / 1000.0
    if ($effChargeW -gt 0.5 -and (-not $Sample.BatteryDischarging)) {
        $headroomW = [Math]::Max(0.0, ($capW - $sysDcW) / 1.06)
        if ($chargeStale -or ($effChargeW -gt ($headroomW + 1.0))) {
            $effChargeW = [Math]::Min($effChargeW, $headroomW)
        }
    }
    $Tracker.PrevSiliconW = $siliconW
    $Tracker.PrevChargeW  = $Sample.ChargeWatts

    $cleanMeasW = $siliconW + $effChargeW
    $cleanOver  = 15.0 + $(if ($cleanMeasW -gt 60.0) { ($cleanMeasW - 60.0) * 0.06 } else { 0.0 })
    $estDcW     = $cleanMeasW + $cleanOver

    $isLoadSample = ($StateName -eq "Active") -and (($cfg.Mode -ne "AlwaysOn") -or ($StateDetail -notlike "*Idle*"))
    $prevSilMax = $Tracker.Silicon.Max
    if ($Sample.HasEnergyMeter -or $Sample.SocWatts -gt 0.05) {
        Add-StatsVal -Bucket $Tracker.Apu -Val $Sample.SocWatts -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.MinBuf.Apu -Val $Sample.SocWatts
        if ($isLoadSample) { Add-StatsVal -Bucket $Tracker.ActApu -Val $Sample.SocWatts -NowUtc $nowUtc }
    }
    if ($Sample.HasNvml -or (-not $Sample.DgpuAwake)) {
        Add-StatsVal -Bucket $Tracker.Dgpu -Val $Sample.DgpuWatts -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.MinBuf.Dgpu -Val $Sample.DgpuWatts
        if ($isLoadSample) { Add-StatsVal -Bucket $Tracker.ActDgpu -Val $Sample.DgpuWatts -NowUtc $nowUtc }
    }
    Add-StatsVal -Bucket $Tracker.Silicon -Val $siliconW -NowUtc $nowUtc
    Add-StatsVal -Bucket $Tracker.SysDc   -Val $sysDcW   -NowUtc $nowUtc
    Add-StatsVal -Bucket $Tracker.EstDc   -Val $estDcW   -NowUtc $nowUtc
    Add-StatsVal -Bucket $Tracker.MinBuf.Silicon -Val $siliconW
    Add-StatsVal -Bucket $Tracker.MinBuf.SysDc   -Val $sysDcW
    Add-StatsVal -Bucket $Tracker.MinBuf.EstDc   -Val $estDcW
    if ($isLoadSample) {
        Add-StatsVal -Bucket $Tracker.ActSilicon -Val $siliconW -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.ActSysDc   -Val $sysDcW   -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.ActEstDc   -Val $estDcW   -NowUtc $nowUtc
    }

    if ($siliconW -gt $prevSilMax) {
        $invLoc = [System.Globalization.CultureInfo]::InvariantCulture
        $Tracker.PeakSiliconLocal = $nowLoc
        $gStr = if ($Sample.HasNvml -and $Sample.DgpuTempC -gt 0) { "$($Sample.DgpuTempC)C" } else { "N/A" }
        $cStr = if ($Sample.HasCpuTemp -and $Sample.CpuTempC -gt 0) { [string]::Format($invLoc, "{0:F1}C", $Sample.CpuTempC) } else { "N/A" }
        $Tracker.PeakSiliconDetail = [string]::Format($invLoc, "APU {0:F1}W + dGPU {1:F1}W | GPU {2} / CPU {3}", $Sample.SocWatts, $Sample.DgpuWatts, $gStr, $cStr)
    }

    if ($Sample.HasNvml -and $Sample.DgpuAwake -and $Sample.DgpuTempC -gt 0) {
        Add-StatsVal -Bucket $Tracker.GpuTemp -Val ([double]$Sample.DgpuTempC) -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.MinBuf.GpuTemp -Val ([double]$Sample.DgpuTempC)
    }
    if ($Sample.HasCpuTemp -and $Sample.CpuTempC -gt 0.0) {
        Add-StatsVal -Bucket $Tracker.CpuTemp -Val $Sample.CpuTempC -NowUtc $nowUtc
        Add-StatsVal -Bucket $Tracker.MinBuf.CpuTemp -Val $Sample.CpuTempC
    }

    # Battery & True mWh AC Drain Audit
    if ($Sample.BatteryPercent -ge 0) { $Tracker.CurBattPct = $Sample.BatteryPercent }
    if ($Sample.RemainingCapacityMwh -gt 0) { $Tracker.CurRemMwh = [uint32]$Sample.RemainingCapacityMwh }
    if ($Sample.MaxCapacityMwh -gt 0) { $Tracker.MaxCapMwh = [uint32]$Sample.MaxCapacityMwh }
    if ($effChargeW -gt $Tracker.MaxChargeW) { $Tracker.MaxChargeW = $effChargeW }

    $drainAlertNow = $false
    if ($Sample.AcOnline) {
        if (-not $Tracker.WasAcOnline) {
            # Re-plugged AC: reset AC capacity baseline so prior on-battery discharge isn't blamed on AC
            $Tracker.PeakRemMwhAc = [uint32]$Sample.RemainingCapacityMwh
            $Tracker.LastLoggedDropMwh = [uint32]0
        }
        $Tracker.WasAcOnline = $true

        if ($Sample.BatteryPercent -ge 0) {
            if ($Tracker.StartBattPct -lt 0) { $Tracker.StartBattPct = $Sample.BatteryPercent }
            if ($Tracker.MinBattPctAc -lt 0 -or $Sample.BatteryPercent -lt $Tracker.MinBattPctAc) { $Tracker.MinBattPctAc = $Sample.BatteryPercent }
        }
        if ($Sample.RemainingCapacityMwh -gt 0) {
            if ($Tracker.StartRemMwh -eq 0) { $Tracker.StartRemMwh = [uint32]$Sample.RemainingCapacityMwh }
            if ($Sample.RemainingCapacityMwh -gt $Tracker.PeakRemMwhAc) {
                $Tracker.PeakRemMwhAc = [uint32]$Sample.RemainingCapacityMwh
                $Tracker.LastLoggedDropMwh = [uint32]0
            }
            if ($Tracker.MinRemMwhAc -eq 0 -or $Sample.RemainingCapacityMwh -lt $Tracker.MinRemMwhAc) {
                $Tracker.MinRemMwhAc = [uint32]$Sample.RemainingCapacityMwh
            }
        }

        $curDrop = if ($Tracker.PeakRemMwhAc -gt $Sample.RemainingCapacityMwh -and $Sample.RemainingCapacityMwh -gt 0) { [uint32]($Tracker.PeakRemMwhAc - $Sample.RemainingCapacityMwh) } else { [uint32]0 }
        if ($curDrop -gt $Tracker.MaxMwhDropAc) { $Tracker.MaxMwhDropAc = $curDrop }
        if ($curDrop -gt $Tracker.MinBuf.MaxMwhDrop) { $Tracker.MinBuf.MaxMwhDrop = $curDrop }

        $rateDrain = ($Sample.BatteryDischarging -or $Sample.DischargeWatts -ge 0.10)
        $mwhDrain  = ($curDrop -ge 80)
        if ($rateDrain) {
            $Tracker.EverDrainedAc = $true
            $Tracker.TotalDrainSec += $dtSec
            if ($Sample.DischargeWatts -gt $Tracker.PeakDrainW) { $Tracker.PeakDrainW = $Sample.DischargeWatts }
        }
        if ($mwhDrain) { $Tracker.EverDrainedAc = $true }

        $newDropStep = ($mwhDrain -and ($curDrop -ge ($Tracker.LastLoggedDropMwh + 80)))
        if (($rateDrain -and (($NowMonoMs - $Tracker.LastDrainLogMonoMs) -ge 15000)) -or $newDropStep) {
            $Tracker.DrainEventsCount++
            $Tracker.LastDrainLogMonoMs = $NowMonoMs
            if ($curDrop -gt $Tracker.LastLoggedDropMwh) { $Tracker.LastLoggedDropMwh = $curDrop }
            $invR = [System.Globalization.CultureInfo]::InvariantCulture
            $reasonTxt = if ($rateDrain -and $mwhDrain) { [string]::Format($invR, "Rate -{0:F1}W / -{1}mWh", $Sample.DischargeWatts, $curDrop) } elseif ($rateDrain) { [string]::Format($invR, "Rate -{0:F2}W", $Sample.DischargeWatts) } else { [string]::Format($invR, "Cap -{0}mWh", $curDrop) }
            $stLbl = if ($StateDetail) { "$StateName ($StateDetail)" } else { $StateName }
            $entry = [ordered]@{
                AtLocal  = $nowLoc
                Reason   = $reasonTxt
                BattPct  = $Sample.BatteryPercent
                RemMwh   = [uint32]$Sample.RemainingCapacityMwh
                DrainW   = [Math]::Round($Sample.DischargeWatts, 2)
                ApuW     = [Math]::Round($Sample.SocWatts, 1)
                DgpuW    = [Math]::Round($Sample.DgpuWatts, 1)
                EstDcW   = [Math]::Round($estDcW, 1)
                GpuTempC = $Sample.DgpuTempC
                CpuTempC = if ($Sample.HasCpuTemp) { [Math]::Round($Sample.CpuTempC, 1) } else { -1.0 }
                State    = $stLbl
            }
            [void]$Tracker.DrainLog.Add($entry)
            while ($Tracker.DrainLog.Count -gt 15) { $Tracker.DrainLog.RemoveAt(0) }
            $drainAlertNow = $true
        }
    } else {
        $Tracker.WasAcOnline = $false
    }

    if (($NowMonoMs - $Tracker.LastCsvMonoMs) -ge 60000) {
        $Tracker.LastCsvMonoMs = $NowMonoMs
        Add-HistoryCsvRow -Tracker $Tracker -StateLabel $StateName -Sample $Sample
    }
    if ($drainAlertNow -or (($NowMonoMs - $Tracker.LastFlushMonoMs) -ge 15000)) {
        $Tracker.LastFlushMonoMs = $NowMonoMs
        Save-DaemonStats -Tracker $Tracker -CurrentState $StateName -CurrentDetail $StateDetail
    }
}

function Open-PawnIoWithRetry {
    param([int]$MaxAttempts = 10, [int]$DelayMs = 2000)
    $lastErr = $null
    for ($i = 1; $i -le $MaxAttempts; $i++) {
        try {
            $bridge.OpenAndLoad($blobBytes)
            if ($i -gt 1) {
                Write-Log ("PawnIO driver initialized on attempt #{0}." -f $i)
            }
            return
        } catch {
            $lastErr = $_
            if ($i -lt $MaxAttempts) {
                Write-Log ("PawnIO open attempt #{0}/{1} failed ({2}); retrying in {3}ms..." -f $i, $MaxAttempts, $_.Exception.Message, $DelayMs) "WARN"
                if ((-not $DiagnosticOnly) -and (Test-StopRequested)) {
                    throw "Stop requested while waiting for PawnIO driver."
                }
                Start-Sleep -Milliseconds $DelayMs
            }
        }
    }
    throw $lastErr.Exception
}

function Invoke-WithEcLock {
    param([scriptblock]$Action, [int]$TimeoutMs = 1500)
    $acquired = $false
    try {
        try {
            $acquired = $ecMutex.WaitOne($TimeoutMs)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (-not $acquired) {
            throw "Timed out waiting for Global\Access_EC mutex."
        }
        return & $Action
    } finally {
        if ($acquired) {
            try { $ecMutex.ReleaseMutex() } catch { }
        }
    }
}

function Invoke-SmbusReadWithRetry {
    param(
        [byte]$Reg,
        [scriptblock]$Validator = $null,
        [int]$Retries = $MaxReadRetries
    )
    $hasValue = $false
    $lastVal  = [uint16]0
    $lastErr  = $null

    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        try {
            $val = Invoke-WithEcLock -TimeoutMs 1500 -Action {
                return [uint16]$bridge.ReadSmbusWord($SmbusChannel, $ChargerSlave, $Reg)
            }
            $hasValue = $true
            $lastVal  = [uint16]$val
            $lastErr  = $null
            if ($null -eq $Validator -or (& $Validator $lastVal)) {
                return @{ Ok = $true; Value = $lastVal; Attempts = $attempt }
            }
        } catch [EcBusyForOsException] {
            $lastErr = $_
            if ($attempt -lt $Retries) {
                Start-Sleep -Milliseconds 200
                continue
            }
        } catch {
            $lastErr = $_
        }

        if ($attempt -lt $Retries) {
            Start-Sleep -Milliseconds $ReadRetryDelayMs
        }
    }

    if (-not $hasValue -and $null -ne $lastErr) {
        throw $lastErr.Exception
    }
    return @{ Ok = $false; Value = $lastVal; Attempts = $Retries }
}

function Invoke-WriteAndVerifyIin {
    param([uint16]$TargetWord)
    $lastErr      = $null
    $lastReadback = [uint16]0

    for ($try = 1; $try -le $MaxWriteVerifyTries; $try++) {
        $lastErr = $null
        if ([SmbusIinEcBridgeV7]::GetAcLineStatus() -ne 1) {
            return @{ Verified = $false; AcUnplugged = $true; Attempts = $try; Readback = [uint16]0 }
        }

        try {
            Invoke-WithEcLock -TimeoutMs 500 -Action {
                $bridge.WriteSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost, $TargetWord)
            }
            Start-Sleep -Milliseconds 25

            $rb = Invoke-SmbusReadWithRetry -Reg $RegIinHost -Validator { param($v) $v -eq $TargetWord } -Retries 2
            $lastReadback = [uint16]$rb.Value
            if ($rb.Value -eq $TargetWord) {
                return @{ Verified = $true; AcUnplugged = $false; Attempts = $try; Readback = $rb.Value }
            }
            if ($try -ge 2) {
                Write-Log ("Write verification mismatch on attempt #{0}: wrote 0x{1:X4}, read back 0x{2:X4}; retrying..." -f $try, $TargetWord, $rb.Value) "WARN"
            }
        } catch [EcBusyForOsException] {
            # Re-throw immediately so main loop yields politely to ACPI.sys / NitroSense
            throw
        } catch {
            $lastErr = $_
        }

        if ($try -lt $MaxWriteVerifyTries) {
            Start-Sleep -Milliseconds $ReadRetryDelayMs
        }
    }

    if ($null -ne $lastErr) {
        throw $lastErr.Exception
    }
    return @{ Verified = $false; AcUnplugged = $false; Attempts = $MaxWriteVerifyTries; Readback = $lastReadback }
}

function Invoke-HardwareDiagnostic {
    param([switch]$RequireAcCheck)
    if (-not $bridge.IsOpen) {
        Open-PawnIoWithRetry -MaxAttempts 5 -DelayMs 1000
    }

    $pwr    = [SmbusIinEcBridgeV7]::GetPowerSnapshot()
    $acLine = $pwr.ACLineStatus

    $ec04 = -1
    $ec04BusyErr = $null
    for ($i = 1; $i -le 6; $i++) {
        $ec04BusyErr = $null
        try {
            $ec04 = Invoke-WithEcLock -TimeoutMs 1500 -Action { return [int]$bridge.ReadEcRam(0x04) }
            if ($ec04 -ge 0) { break }
            Start-Sleep -Milliseconds $ReadRetryDelayMs
        } catch [EcBusyForOsException] {
            $ec04BusyErr = $_
            if ($i -lt 6) { Start-Sleep -Milliseconds 200 }
        }
    }
    if ($ec04 -lt 0 -and $null -ne $ec04BusyErr) {
        throw $ec04BusyErr.Exception
    }

    $mfgRes = Invoke-SmbusReadWithRetry -Reg $RegMfgId -Validator { param($v) $v -eq $ExpectedMfgId }
    $devRes = Invoke-SmbusReadWithRetry -Reg $RegDevId -Validator { param($v) $v -eq $ExpectedDevId }

    $onBarrelAc   = ($acLine -eq 1) -and ($ec04 -eq $ExpectedEc04)
    $iinValidator = { param($v) (($v -band 0x003F) -eq 0) -and ($v -ge $MinStockRead) -and ($v -le $MaxStockRead) }
    $iinVal       = [uint16]0

    if ($onBarrelAc) {
        $haveCandidate = $false
        $lastCandidate = [uint16]0
        $confirmedIin  = $false

        for ($k = 1; $k -le ($MaxReadRetries + 1); $k++) {
            $r = Invoke-SmbusReadWithRetry -Reg $RegIinHost -Validator $iinValidator -Retries 2
            $iinVal = $r.Value
            if ($r.Ok) {
                if ($haveCandidate -and $iinVal -eq $lastCandidate) {
                    $confirmedIin = $true
                    break
                }
                $lastCandidate = $iinVal
                $haveCandidate = $true
            }
            if ($k -le $MaxReadRetries) { Start-Sleep -Milliseconds 15 }
        }
        if (-not $confirmedIin -and $haveCandidate) {
            $iinVal = $lastCandidate
        }
    } else {
        $r = Invoke-SmbusReadWithRetry -Reg $RegIinHost
        $iinVal = $r.Value
    }

    $iinInfo  = Format-ApproxWatts -WordVal $iinVal
    $battText = if ($pwr.BatteryPercent -le 100) { "{0}%" -f $pwr.BatteryPercent } else { "N/A" }
    $chgText  = if ($pwr.IsCharging) { "Charging" } else { "Idle/Full" }
    Write-Log ("DIAG: ACLine={0}, Battery={1} ({2}), EC[0x04]=0x{3:X2}, MfgID=0x{4:X4}, DevID=0x{5:X4}, IIN_HOST=0x{6:X4} ({7})" -f $acLine, $battText, $chgText, $ec04, $mfgRes.Value, $devRes.Value, $iinVal, $iinInfo)

    if ($mfgRes.Value -ne $ExpectedMfgId) {
        throw ("DIAG FAILED: Unexpected Charger Manufacturer ID 0x{0:X4} (expected 0x{1:X4} TI)." -f $mfgRes.Value, $ExpectedMfgId)
    }
    if ($devRes.Value -ne $ExpectedDevId) {
        throw ("DIAG FAILED: Unexpected Charger Device ID 0x{0:X4} (expected 0x{1:X4} BQ24780S)." -f $devRes.Value, $ExpectedDevId)
    }
    if ($ec04 -lt 0) {
        throw "DIAG FAILED: Could not read EC[0x04]."
    }

    if ($onBarrelAc) {
        if ((($iinVal -band 0x003F) -ne 0) -or $iinVal -lt $MinStockRead -or $iinVal -gt $MaxStockRead) {
            throw ("DIAG FAILED: IIN_HOST on barrel AC is 0x{0:X4} (outside expected 5 mOhm range 0x{1:X4}..0x{2:X4}). Aborting to protect hardware." -f $iinVal, $MinStockRead, $MaxStockRead)
        }
        if ($pwr.IsCharging -and $DiagnosticOnly) {
            Write-Log "SAFETY NOTE: Battery is actively charging. Avoid sustained heavy gaming/stress loads while charging to reduce total adapter/VRM heat." "WARN"
        }
    } elseif ($RequireAcCheck) {
        Write-Log ("DIAG NOTE: Not currently on stock 135W barrel profile (ACLine={0}, EC[0x04]=0x{1:X2}). Hardware ID verified; loop will stay in Standby until barrel AC is plugged in." -f $acLine, $ec04) "WARN"
    }

    return @{
        Passed     = $true
        AcLine     = $acLine
        OnBarrelAc = $onBarrelAc
        IsCharging = $pwr.IsCharging
        MfgId      = $mfgRes.Value
        DevId      = $devRes.Value
        Ec04       = $ec04
        Iin        = $iinVal
    }
}

$statsTracker = $null

try {
    # Retry PawnIO open at cold boot (driver service may still be initializing)
    $bootAttempts = if ($DiagnosticOnly) { 3 } else { 10 }
    Open-PawnIoWithRetry -MaxAttempts $bootAttempts -DelayMs 2000

    # Mandatory startup hardware diagnostic (yield & retry briefly if ACPI.sys / NitroSense holds EC busy at boot)
    $diag = $null
    $diagMaxTries = if ($DiagnosticOnly) { 3 } else { 6 }
    for ($dTry = 1; $dTry -le $diagMaxTries; $dTry++) {
        try {
            $diag = Invoke-HardwareDiagnostic -RequireAcCheck
            break
        } catch [EcBusyForOsException] {
            if ($dTry -ge $diagMaxTries) { throw }
            Write-Log ("Startup diagnostic yielded to OS/ACPI EC activity (attempt #{0}/{1}); retrying in 500ms..." -f $dTry, $diagMaxTries) "WARN"
            Start-Sleep -Milliseconds 500
        }
    }

    $targetDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
    if ($DiagnosticOnly) {
        $diagTele = $telemetry.Sample()
        Write-Log ("DIAG PASSED (v{0}): Model={1}, Profile={2} (0x{3:X4} = {4}), Mode={5}, PhaseLock={6}, Poll={7}ms." -f $ScriptVersion, $modelGuidance.Chassis, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.Mode, $cfg.PhaseLockEnabled, $cfg.PollIntervalMs)
        Write-Log ("TELEMETRY (Zero-EC): EnergyMeter={0}, NVML={1}, APU={2:F1}W, dGPU={3:F1}W, Batt={4:+0.00;-0.00;0.00}W, EstDC={5:F1}W" -f $diagTele.HasEnergyMeter, $diagTele.HasNvml, $diagTele.SocWatts, $diagTele.DgpuWatts, $diagTele.BatteryRateWatts, $diagTele.EstimatedDcWatts)
        if ($cfg.TargetWord -gt $modelGuidance.Max180BrickWord) {
            Write-Log "SAFETY NOTICE: Current target (>170W) REQUIRES a 230W barrel adapter (~180 W DC leaves minimal OCP margin on a 180W brick)." "WARN"
        } else {
            Write-Log "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Verify at least a 180W barrel adapter is physically connected." "WARN"
        }
        exit 0
    }

    if (Test-StopRequested) {
        Write-Log "Stop signal already pending during startup. Exiting cleanly."
        exit 0
    }
    Set-Content -Path $PidFile -Value $PID -Encoding ASCII -Force

    # Prime telemetry baseline (>= 400 ms so Windows Energy Meter delivers its first real non-zero reading)
    Start-Sleep -Milliseconds 400
    $initTele = $telemetry.Sample()

    Write-Log ("DAEMON STARTED (v{0}, base v{1}, PID={2}): Profile={3}, Target=0x{4:X4} ({5}), Mode={6}, DualPace=True, PhaseLock={7}, EventShield={8} ({9} OS hooks), LoadPoll={10}ms, IdlePoll={11}ms, WakeDC>={12:F0}W (Cooldown={13}s)" -f $ScriptVersion, $UpstreamBaseVersion, $PID, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.Mode, $cfg.PhaseLockEnabled, $cfg.EventShieldEnabled, $(if ($null -ne $eventShield) { $eventShield.RegisteredCallbacks } else { 0 }), $cfg.PollIntervalMs, $cfg.IdlePollIntervalMs, $cfg.WakeDcWatts, $cfg.IdleCooldownSec)
    Write-Log ("ZERO-EC SENSORS: EnergyMeter={0}, NVML={1}, Live APU={2:F1}W, dGPU={3:F1}W, Batt={4:+0.00;-0.00;0.00}W, EstDC={5:F1}W" -f $initTele.HasEnergyMeter, $initTele.HasNvml, $initTele.SocWatts, $initTele.DgpuWatts, $initTele.BatteryRateWatts, $initTele.EstimatedDcWatts)
    if ($cfg.TargetWord -gt $modelGuidance.Max180BrickWord) {
        Write-Log "SAFETY NOTICE: 180W profile (0x1200) REQUIRES a 230W barrel adapter. Do NOT use a 135W or 180W brick with 0x1200." "WARN"
    } else {
        Write-Log "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Ensure a 180W or 230W barrel adapter is physically connected." "WARN"
    }

    # Monotonic Stopwatch for all periodic intervals (immune to NTP/clock jumps)
    $monoSw               = [System.Diagnostics.Stopwatch]::StartNew()
    $lastWallUtc          = [DateTime]::UtcNow
    $lastMonoMs           = $monoSw.ElapsedMilliseconds
    $lastConfigCheckMs    = $monoSw.ElapsedMilliseconds
    $lastStatusLogMs      = $monoSw.ElapsedMilliseconds
    $lastErrorLogMs       = -60000L
    $lastHighLoadMonoMs   = $monoSw.ElapsedMilliseconds

    # Phase-lock reset period tracker (learns actual EC reset interval ~5.6s on KH62H)
    $resetIntervals         = New-Object 'System.Collections.Generic.List[int]'
    $lastReapplyMonoMs      = -1L
    $phaseQuietMs           = 0
    $idlePhaseQuietMs       = 0
    $phaseSynced            = $false
    $pollsSinceReapply      = 0
    $didPhaseQuietSleep     = $false
    $lastQuietElapsedMs     = 0
    $consecutiveEarlyResets = 0
    $quietAbortedForDrain   = $false
    $lastLoadPaceMonoMs     = $monoSw.ElapsedMilliseconds
    $isLoadPace             = $true
    $lastPollUsedIdlePace   = $false
    $prevActiveEffDc        = -1.0
    $lastPublishedPaceTag   = ""
    $ecoPeakRemMwh          = [uint32]0
    $paceTag                = "Load"
    $curActivePollMs        = $cfg.PollIntervalMs
    $curTargetQuietMs       = 0

    # Shared phase-lock state reset helper (uses explicit $script: scope so PSScriptAnalyzer sees zero unused locals)
    function Reset-PhaseState {
        param([switch]$Full)
        $script:lastReapplyMonoMs      = -1L
        $script:phaseSynced            = $false
        $script:pollsSinceReapply      = 0
        $script:didPhaseQuietSleep     = $false
        $script:lastQuietElapsedMs     = 0
        $script:consecutiveEarlyResets = 0
        $script:quietAbortedForDrain   = $false
        $script:lastPollUsedIdlePace   = $false
        $script:lastLoadPaceMonoMs     = $script:monoSw.ElapsedMilliseconds
        $script:isLoadPace             = $true
        $script:prevActiveEffDc        = -1.0
        $script:lastPublishedPaceTag   = ""
        $script:ecoPeakRemMwh          = [uint32]0
        $script:curTargetQuietMs       = 0
        if ($Full) {
            $script:resetIntervals.Clear()
            $script:phaseQuietMs       = 0
            $script:idlePhaseQuietMs   = 0
        }
    }

    $activeTickCount        = 0
    $consecutiveErrors      = 0
    $reapplyCount           = 0
    $smartWakeCount         = 0
    $smartWakeStreak        = 0
    $smartNoSensorStreak    = 0
    $prevEffectiveDc        = -1.0
    $recoveredGlitchCount   = 0
    $writeVerifyRetries     = 0
    $wasShieldPaused      = $false
    $lastShieldReason     = ""
    $lastStandbyEc04      = -2
    $lastKnownIin         = [uint16]$diag.Iin
    $knownStockIin        = if ($diag.OnBarrelAc -and $diag.Iin -lt $cfg.TargetWord) { [uint16]$diag.Iin } else { [uint16]0 }
    $allowDowngradeUntil  = if ($diag.OnBarrelAc -and $diag.Iin -gt $cfg.TargetWord -and $diag.Iin -le $MaxSafeTarget) { [uint16]$diag.Iin } else { [uint16]0 }
    $logNextEnforce       = $true
    $statsTracker         = New-StatsTracker -InitialSample $initTele -NowMonoMs $monoSw.ElapsedMilliseconds

    if (-not $diag.OnBarrelAc) {
        $state = "Standby"
        $bridge.Dispose()
        Write-Log "Initial state: STANDBY (waiting for AC online and stock 135W barrel profile, EC[0x04]=0x06)."
        Publish-DaemonState -StateName "Standby" -Detail "Waiting for Barrel AC" -PawnIoOpen $false
    } elseif ($cfg.Mode -eq "Smart" -and (-not (Test-SmartDemandWake -Sample $initTele -Config $cfg))) {
        $state = "EcoStandby"
        # Close PawnIO handle immediately so idle/desktop usage has ZERO PawnIO handles & ZERO EC traffic!
        $bridge.Dispose()
        $initEffDc = Get-EffectiveDcWatts -Sample $initTele
        Write-Log ("Initial state: ECO STANDBY (Mode=Smart, EstDC={0:F1}W < {1:F0}W -> ZERO EC/PawnIO traffic until load rises)." -f $initEffDc, $cfg.WakeDcWatts)
        Publish-DaemonState -StateName "EcoStandby" -Detail "Idle / Light Load (0 EC calls)" -PawnIoOpen $false
    } else {
        $state = "Active"
        $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
        Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -PawnIoOpen $true -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
    }
    Save-DaemonStats -Tracker $statsTracker -CurrentState $state -CurrentDetail ("Initialized " + $cfg.Profile)

    while ($true) {
        if (Test-StopRequested) {
            Write-Log "Stop signal received. Shutting down daemon cleanly."
            break
        }
        if (Test-Path $ResetStatsFlag) {
            Remove-Item -Path $ResetStatsFlag -Force -ErrorAction SilentlyContinue
            $rstTele = $telemetry.Sample()
            $statsTracker = New-StatsTracker -InitialSample $rstTele -NowMonoMs $monoSw.ElapsedMilliseconds
            Write-Log "Session stats reset by user (reset_stats.flag)."
            Save-DaemonStats -Tracker $statsTracker -CurrentState $state -CurrentDetail "Stats Reset"
        }

        $nowWallUtc = [DateTime]::UtcNow
        $nowMonoMs  = $monoSw.ElapsedMilliseconds
        $wallJumpS  = ($nowWallUtc - $lastWallUtc).TotalSeconds
        $monoJumpS  = ($nowMonoMs - $lastMonoMs) / 1000.0
        $lastWallUtc = $nowWallUtc
        $lastMonoMs  = $nowMonoMs

        if (($wallJumpS -gt 10.0 -or $monoJumpS -gt 10.0) -and $cfg.EventShieldEnabled -and ($null -ne $eventShield)) {
            $eventShield.OnWallOrMonoJumpDetected()
        }

        # OS Event Shield check (Zero-EC): immediately closes PawnIO & pauses during Suspend/Resume,
        # Lid Close/Open, Display Off/Wake, NitroSense / Power Plan switch, Win+L Lock, Fast User Switch!
        $shieldResumeNeeded = $false
        if ($cfg.EventShieldEnabled -and ($null -ne $eventShield)) {
            $eventShield.PollTransitions()
            $shReason = ""
            $shRemMs  = 0
            if ($eventShield.IsPaused([ref]$shReason, [ref]$shRemMs)) {
                if ($bridge.IsOpen) { $bridge.Dispose() }
                if ((-not $wasShieldPaused) -or ($shReason -ne $lastShieldReason)) {
                    $wasShieldPaused  = $true
                    $lastShieldReason = $shReason
                    Reset-PhaseState
                    $smartWakeStreak = 0
                    $smartNoSensorStreak = 0
                    $prevEffectiveDc = -1.0
                    Write-Log ("EVENT SHIELD PAUSE: {0} (pausing {1:F1}s, PawnIO CLOSED -> 0 EC traffic)." -f $shReason, ($shRemMs / 1000.0))
                    Publish-DaemonState -StateName "EventPaused" -Detail $shReason -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $eventShield.PauseEventCount -PawnIoOpen $false
                }
                $shTele = $telemetry.Sample()
                Update-StatsSample -Tracker $statsTracker -Sample $shTele -StateName "EventPaused" -StateDetail $shReason -NowMonoMs $monoSw.ElapsedMilliseconds
                Start-Sleep -Milliseconds 200
                continue
            } elseif ($wasShieldPaused) {
                $wasShieldPaused = $false
                $shieldResumeNeeded = $eventShield.ConsumeResumeFlag()
                if (-not $shieldResumeNeeded) {
                    Write-Log ("EVENT SHIELD RESUME: '{0}' settled; resuming {1} engine." -f $lastShieldReason, $cfg.Mode)
                }
                $lastShieldReason = ""
                if (-not $shieldResumeNeeded) {
                    $shCount = $eventShield.PauseEventCount
                    if ($state -eq "Active" -and $cfg.Mode -eq "Smart") {
                        # Re-evaluate load cleanly after OS transition so we never wake PawnIO unnecessarily
                        $postShieldTele = $telemetry.Sample()
                        if (-not (Test-SmartDemandWake -Sample $postShieldTele -Config $cfg)) {
                            $state = "EcoStandby"
                            if ($bridge.IsOpen) { $bridge.Dispose() }
                            Publish-DaemonState -StateName "EcoStandby" -Detail "Post-Event Idle (0 EC calls)" -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                            Save-DaemonStats -Tracker $statsTracker -CurrentState "EcoStandby" -CurrentDetail "Post-Event Idle"
                        } else {
                            $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                            $logNextEnforce = $true
                            Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -PhaseQuietMs 0 -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $bridge.IsOpen -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
                            Save-DaemonStats -Tracker $statsTracker -CurrentState "Active" -CurrentDetail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]")
                        }
                    } elseif ($state -eq "Active") {
                        $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                        $logNextEnforce = $true
                        Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -PhaseQuietMs 0 -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $bridge.IsOpen -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
                        Save-DaemonStats -Tracker $statsTracker -CurrentState "Active" -CurrentDetail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]")
                    } elseif ($state -eq "EcoStandby") {
                        Publish-DaemonState -StateName "EcoStandby" -Detail "Idle / Light Load (0 EC calls)" -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                        Save-DaemonStats -Tracker $statsTracker -CurrentState "EcoStandby" -CurrentDetail "Idle / Light Load"
                    } else {
                        Publish-DaemonState -StateName "Standby" -Detail "Standby (Post-Event)" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $bridge.IsOpen -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                        Save-DaemonStats -Tracker $statsTracker -CurrentState "Standby" -CurrentDetail "Standby (Post-Event)"
                    }
                }
            } elseif ($eventShield.ConsumeResumeFlag()) {
                $shieldResumeNeeded = $true
            }
        }

        # True sleep/hibernate/Modern-Standby resume (kernel callback OR wall-clock jump > 10s)
        if ($shieldResumeNeeded -or $wallJumpS -gt 10.0 -or $monoJumpS -gt 10.0) {
            Write-Log ("Power resume / suspend gap detected (callback={0}, wall={1:N1}s, mono={2:N1}s). Re-initializing PawnIO and re-verifying hardware..." -f $shieldResumeNeeded, $wallJumpS, $monoJumpS)
            if (-not $shieldResumeNeeded) {
                for ($w = 0; $w -lt 20; $w++) {
                    if (Test-StopRequested) { break }
                    Start-Sleep -Milliseconds 100
                }
            }
            if (Test-StopRequested) { break }
            try {
                Open-PawnIoWithRetry -MaxAttempts 5 -DelayMs 1000
                $resumeDiag = Invoke-HardwareDiagnostic -RequireAcCheck
                $lastStandbyEc04 = -2
                $lastKnownIin = [uint16]$resumeDiag.Iin
                if ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -lt $cfg.TargetWord) {
                    $knownStockIin = [uint16]$resumeDiag.Iin
                } elseif ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -gt $cfg.TargetWord -and $resumeDiag.Iin -le $MaxSafeTarget) {
                    $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$resumeDiag.Iin)
                }
                $consecutiveErrors = 0
                $activeTickCount = 0
                Reset-PhaseState -Full
                $logNextEnforce = $true
                $lastStatusLogMs = $monoSw.ElapsedMilliseconds

                $resTele = $telemetry.Sample()
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                if (-not $resumeDiag.OnBarrelAc) {
                    $state = "Standby"
                    $bridge.Dispose()
                    Publish-DaemonState -StateName "Standby" -Detail "Post-Resume Standby" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                } elseif ($cfg.Mode -eq "Smart" -and (-not (Test-SmartDemandWake -Sample $resTele -Config $cfg))) {
                    $state = "EcoStandby"
                    $bridge.Dispose()
                    Write-Log ("Post-resume state: ECO STANDBY (Measured={0:F1}W -> ZERO EC/PawnIO traffic)." -f $resTele.MeasuredWatts)
                    Publish-DaemonState -StateName "EcoStandby" -Detail "Post-Resume Idle (0 EC calls)" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                } else {
                    $state = "Active"
                    $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                    Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
                }
                Save-DaemonStats -Tracker $statsTracker -CurrentState $state -CurrentDetail "Post-Resume"
            } catch {
                Write-Log ("Post-resume diagnostic failed: " + $_.Exception.Message) "ERROR"
                $state = "Standby"
                $bridge.Dispose()
                $lastStandbyEc04 = -2
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail "Post-Resume Recovery" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Save-DaemonStats -Tracker $statsTracker -CurrentState "Standby" -CurrentDetail "Post-Resume Recovery"
                Start-Sleep -Milliseconds 1500
            }
            $lastWallUtc = [DateTime]::UtcNow
            $lastMonoMs  = $monoSw.ElapsedMilliseconds
        }

        if (($nowMonoMs - $lastConfigCheckMs) -ge 2000) {
            $lastConfigCheckMs = $nowMonoMs
            if (Test-Path $ConfigPath) {
                $wt = (Get-Item $ConfigPath).LastWriteTimeUtc
                if ($wt -ne $cfgLastWrite) {
                    try {
                        $newCfg = Read-Config -Path $ConfigPath -ModelGuidance $modelGuidance -ForceOverride:$Force.IsPresent
                        $oldTarget = [uint16]$cfg.TargetWord
                        $oldMode   = $cfg.Mode
                        $targetChanged = ($newCfg.TargetWord -ne $oldTarget)
                        $cfg = $newCfg
                        $cfgLastWrite = $wt
                        if ($targetChanged) {
                            $logNextEnforce = $true
                            if ($cfg.TargetWord -lt $oldTarget) {
                                $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$oldTarget)
                            }
                        }
                        if (-not $cfg.PhaseLockEnabled) {
                            Reset-PhaseState -Full
                        }
                        if ($oldMode -eq "Smart" -and $cfg.Mode -eq "AlwaysOn" -and $state -eq "EcoStandby") {
                            $state = "Active"
                            $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                            Reset-PhaseState
                            $logNextEnforce = $true
                        }
                        $newTargetDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
                        Write-Log ("CONFIG RELOADED: Profile={0}, Target=0x{1:X4} ({2}), Mode={3}, PhaseLock={4}, EventShield={5}, Cooldown={6}s, LoadPoll={7}ms, IdlePoll={8}ms" -f $cfg.Profile, $cfg.TargetWord, $newTargetDesc, $cfg.Mode, $cfg.PhaseLockEnabled, $cfg.EventShieldEnabled, $cfg.IdleCooldownSec, $cfg.PollIntervalMs, $cfg.IdlePollIntervalMs)
                        $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                        $pubDetail = if ($state -eq "Active") { "Enforcing " + $cfg.Profile + " [" + $paceTag + " " + $curActivePollMs + "ms]" } elseif ($state -eq "EcoStandby") { "Idle / Light Load (0 EC calls)" } else { "Standby" }
                        $pubPace = if ($state -eq "Active") { $paceTag } elseif ($state -eq "Standby") { "Standby" } else { "" }
                        $pubPoll = if ($state -eq "Active") { $curActivePollMs } else { $cfg.StandbyIntervalMs }
                        Publish-DaemonState -StateName $state -Detail $pubDetail -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $bridge.IsOpen -Pace $pubPace -ActivePollMs $pubPoll
                    } catch {
                        Write-Log ("Config reload rejected (keeping previous config): " + $_.Exception.Message) "WARN"
                    }
                }
            }
        }

        $acLine = [SmbusIinEcBridgeV7]::GetAcLineStatus()

        if ($acLine -ne 1) {
            if ($state -ne "Standby" -or $bridge.IsOpen -or $lastStandbyEc04 -ne -2) {
                $unplugMsg = if ($state -ne "Standby") { "AC unplugged (ACLine={0}). Entering STANDBY (PawnIO closed, zero EC/SMBus traffic)." } else { "USB-C PD / non-barrel AC unplugged (ACLine={0}). Closing PawnIO -> On Battery." }
                Write-Log ($unplugMsg -f $acLine)
                $state = "Standby"
                $bridge.Dispose()
                $consecutiveErrors = 0
                Reset-PhaseState
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail "On Battery (PawnIO CLOSED)" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Save-DaemonStats -Tracker $statsTracker -CurrentState "Standby" -CurrentDetail "On Battery"
            }
            $lastStandbyEc04 = -2
            $sbTele = $telemetry.Sample()
            Update-StatsSample -Tracker $statsTracker -Sample $sbTele -StateName "Standby" -StateDetail "On Battery" -NowMonoMs $monoSw.ElapsedMilliseconds
            Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
            continue
        }

        # --- ECO STANDBY (Mode=Smart, Barrel AC, light/idle/install/light-game < WakeDcWatts -> ZERO EC / PawnIO traffic!) ---
        if ($state -eq "EcoStandby") {
            if ($bridge.IsOpen) { $bridge.Dispose() }
            $tele = $telemetry.Sample()
            Update-StatsSample -Tracker $statsTracker -Sample $tele -StateName "EcoStandby" -StateDetail "Idle / Light Load" -NowMonoMs $monoSw.ElapsedMilliseconds
            $curEffDc = Get-EffectiveDcWatts -Sample $tele

            $instantWake   = Test-SmartDemandInstantWake   -Sample $tele -Config $cfg -PrevEffectiveDc $prevEffectiveDc
            $sustainedWake = Test-SmartDemandSustainedWake -Sample $tele -Config $cfg
            if ($tele.RemainingCapacityMwh -gt 0) {
                if ($ecoPeakRemMwh -eq 0 -or $tele.RemainingCapacityMwh -gt $ecoPeakRemMwh) {
                    $ecoPeakRemMwh = [uint32]$tele.RemainingCapacityMwh
                } elseif (($tele.RemainingCapacityMwh + 40) -lt $ecoPeakRemMwh) {
                    $instantWake = $true
                }
            }
            $prevEffectiveDc = $curEffDc
            if ($sustainedWake) { $smartWakeStreak++ } else { $smartWakeStreak = 0 }

            # Rare dual-sensor-missing fallback (no Energy Meter AND no NVML while dGPU awake)
            $dispOffNow = (($null -ne $eventShield) -and $cfg.EventShieldEnabled -and $eventShield.IsDisplayOff)
            if ($tele.DgpuAwake -and (-not $tele.HasNvml) -and (-not $tele.HasEnergyMeter) -and (-not $dispOffNow) -and ($tele.CpuPercent -ge 50.0)) {
                $smartNoSensorStreak++
            } else {
                $smartNoSensorStreak = 0
            }

            if ($cfg.Mode -eq "AlwaysOn" -or $instantWake -or ($smartWakeStreak -ge 2) -or ($smartNoSensorStreak -ge 3)) {
                # Heavy total DC load, fast ramp, or battery discharge detected -> wake PawnIO & enforce TargetWord!
                $smartWakeStreak = 0
                $smartNoSensorStreak = 0
                $prevEffectiveDc = -1.0
                try {
                    Open-PawnIoWithRetry -MaxAttempts 3 -DelayMs 200
                    $quickEc04 = Invoke-WithEcLock -TimeoutMs 500 -Action { return [int]$bridge.ReadEcRam(0x04) }
                    if ($quickEc04 -ne $ExpectedEc04) {
                        Write-Log ("Smart wake noticed non-barrel AC (EC[0x04]=0x{0:X2}). Entering STANDBY." -f $quickEc04) "WARN"
                        $state = "Standby"
                        $bridge.Dispose()
                        $lastStandbyEc04 = $quickEc04
                        $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                        Publish-DaemonState -StateName "Standby" -Detail ("Non-Barrel AC (EC04=0x{0:X2})" -f $quickEc04) -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                        Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                        continue
                    }

                    $smartWakeCount++
                    $state = "Active"
                    $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                    $activeTickCount = 0
                    $consecutiveErrors = 0
                    Reset-PhaseState
                    $logNextEnforce = $true
                    $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                    Write-Log ("SMART WAKE #{0}: EstDC={1:F1}W (APU={2:F1}W, dGPU={3:F1}W, CPU={4:F0}%, Batt={5:+0.00;-0.00;0.00}W) -> Activating {6} (0x{7:X4})." -f $smartWakeCount, $curEffDc, $tele.SocWatts, $tele.DgpuWatts, $tele.CpuPercent, $tele.BatteryRateWatts, $cfg.Profile, $cfg.TargetWord)
                    Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
                    # Fall through directly into Active enforcement on THIS iteration (no extra sleep!)
                } catch [EcBusyForOsException] {
                    $recoveredGlitchCount++
                    Start-Sleep -Milliseconds 150
                    continue
                } catch {
                    $consecutiveErrors++
                    if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                        Write-Log ("Smart wake EC error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                        $lastErrorLogMs = $monoSw.ElapsedMilliseconds
                    }
                    $bridge.Dispose()
                    Start-Sleep -Milliseconds 500
                    continue
                }
            } else {
                if (($monoSw.ElapsedMilliseconds - $lastStatusLogMs) -ge ($StatusIntervalSec * 1000)) {
                    $lastStatusLogMs = $monoSw.ElapsedMilliseconds
                    $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                    Write-Log ("STATUS: State=EcoStandby (0 EC/PawnIO traffic), Mode={0}, Profile={1}, APU={2:F1}W, dGPU={3:F1}W, Batt={4:+0.00;-0.00;0.00}W, EstDC={5:F1}W, SmartWakes={6}, Reapplies={7}, ShieldPauses={8}" -f $cfg.Mode, $cfg.Profile, $tele.SocWatts, $tele.DgpuWatts, $tele.BatteryRateWatts, $tele.EstimatedDcWatts, $smartWakeCount, $reapplyCount, $shCount)
                }
                Start-Sleep -Milliseconds 200
                continue
            }
        }

        # --- STANDBY (Battery or USB-C PD) ---
        if ($state -eq "Standby") {
            $sbPdTele = $telemetry.Sample()
            Update-StatsSample -Tracker $statsTracker -Sample $sbPdTele -StateName "Standby" -StateDetail "USB-C PD / Non-Barrel" -NowMonoMs $monoSw.ElapsedMilliseconds
            if (-not $bridge.IsOpen) {
                try {
                    Open-PawnIoWithRetry -MaxAttempts 3 -DelayMs 1000
                } catch {
                    $consecutiveErrors++
                    if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                        Write-Log ("Standby PawnIO reopen failed (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                        $lastErrorLogMs = $monoSw.ElapsedMilliseconds
                    }
                    Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                    continue
                }
            }

            $standbyEc04 = -1
            try {
                $standbyEc04 = Invoke-WithEcLock -TimeoutMs 500 -Action { return [int]$bridge.ReadEcRam(0x04) }
            } catch [EcBusyForOsException] {
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } catch {
                $consecutiveErrors++
                if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                    Write-Log ("Standby EC[0x04] read error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                    $lastErrorLogMs = $monoSw.ElapsedMilliseconds
                }
                if ($consecutiveErrors -ge 5) {
                    try { $bridge.OpenAndLoad($blobBytes) } catch { }
                    $consecutiveErrors = 0
                }
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            }

            if ($standbyEc04 -lt 0) {
                $consecutiveErrors++
                if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                    Write-Log ("Standby EC[0x04] read timed out (#{0})." -f $consecutiveErrors) "WARN"
                    $lastErrorLogMs = $monoSw.ElapsedMilliseconds
                }
                if ($consecutiveErrors -ge 5) {
                    try { $bridge.OpenAndLoad($blobBytes) } catch { }
                    $consecutiveErrors = 0
                }
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            }

            if ($standbyEc04 -ne $ExpectedEc04) {
                if ($standbyEc04 -ne $lastStandbyEc04) {
                    Write-Log ("AC online with non-barrel / USB-C PD profile (EC[0x04]=0x{0:X2}, expected 0x06). Remaining in STANDBY (zero SMBus traffic)." -f $standbyEc04)
                    $lastStandbyEc04 = $standbyEc04
                    $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                    Publish-DaemonState -StateName "Standby" -Detail ("USB-C PD / Non-Barrel (EC04=0x{0:X2})" -f $standbyEc04) -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true
                }
                $consecutiveErrors = 0
                Start-Sleep -Milliseconds ([Math]::Max(3000, $cfg.StandbyIntervalMs))
                continue
            }

            # Barrel AC detected (ACLine=1, EC[0x04]=0x06): brief settle then full verification
            for ($w = 0; $w -lt 12; $w++) {
                if (Test-StopRequested) { break }
                Start-Sleep -Milliseconds 100
            }
            if (Test-StopRequested) { break }
            if ([SmbusIinEcBridgeV7]::GetAcLineStatus() -ne 1) { continue }

            try {
                $plugDiag = Invoke-HardwareDiagnostic
                if ($plugDiag.OnBarrelAc) {
                    $lastStandbyEc04 = -2
                    $lastKnownIin = [uint16]$plugDiag.Iin
                    if ($plugDiag.Iin -lt $cfg.TargetWord) {
                        $knownStockIin = [uint16]$plugDiag.Iin
                    } elseif ($plugDiag.Iin -gt $cfg.TargetWord -and $plugDiag.Iin -le $MaxSafeTarget) {
                        $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$plugDiag.Iin)
                    }
                    $consecutiveErrors = 0
                    $activeTickCount = 0
                    Reset-PhaseState -Full
                    $logNextEnforce = $true
                    $lastStatusLogMs = $monoSw.ElapsedMilliseconds

                    $plugTele = $telemetry.Sample()
                    $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                    if ($cfg.Mode -eq "Smart" -and (-not (Test-SmartDemandWake -Sample $plugTele -Config $cfg))) {
                        Write-Log ("Barrel AC verified (IIN_HOST=0x{0:X4}). Entering ECO STANDBY (Measured={1:F1}W -> 0 EC/PawnIO traffic until load rises)." -f $plugDiag.Iin, $plugTele.MeasuredWatts)
                        $state = "EcoStandby"
                        $bridge.Dispose()
                        Publish-DaemonState -StateName "EcoStandby" -Detail "Idle / Light Load (0 EC calls)" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                        continue
                    } else {
                        Write-Log ("Barrel AC active (ACLine=1, EC[0x04]=0x06, IIN_HOST=0x{0:X4}). Resuming ACTIVE enforcement -> 0x{1:X4}." -f $plugDiag.Iin, $cfg.TargetWord)
                        $state = "Active"
                        $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                        Publish-DaemonState -StateName "Active" -Detail ("Enforcing " + $cfg.Profile + " [Load " + $cfg.PollIntervalMs + "ms]") -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace "Load" -ActivePollMs $cfg.PollIntervalMs
                    }
                } else {
                    Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                    continue
                }
            } catch [EcBusyForOsException] {
                $recoveredGlitchCount++
                Start-Sleep -Milliseconds 500
                continue
            } catch {
                $consecutiveErrors++
                if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                    Write-Log ("Plug-in verification error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                    $lastErrorLogMs = $monoSw.ElapsedMilliseconds
                }
                if ($consecutiveErrors -ge 5) {
                    try { $bridge.OpenAndLoad($blobBytes) } catch { }
                    $consecutiveErrors = 0
                }
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            }
        }

        # --- ACTIVE STATE (Enforcing TargetWord with Atomic 2-Burst SMBus + Phase-Locked Quiet Window) ---
        try {
            if (-not $bridge.IsOpen) {
                Open-PawnIoWithRetry -MaxAttempts 3 -DelayMs 500
            }

            # Sample native zero-EC telemetry to drive Dual-Pace AlwaysOn, Thermal Guard, and Smart cooldown
            $activeTele = $telemetry.Sample()
            $curActiveEffDc = Get-EffectiveDcWatts -Sample $activeTele
            $hotEcNow = Test-ThermalAggressiveZone -Sample $activeTele
            $veryHotEcNow = Test-ThermalVeryHotZone -Sample $activeTele
            $wantsLoadPace = ($cfg.Mode -ne "AlwaysOn") -or (-not $phaseSynced) -or (Test-ActiveLoadPace -Sample $activeTele -PrevEffectiveDc $prevActiveEffDc)
            $prevActiveEffDc = $curActiveEffDc
            if ($wantsLoadPace) {
                $lastLoadPaceMonoMs = $monoSw.ElapsedMilliseconds
            }
            $isLoadPace = $wantsLoadPace -or (($monoSw.ElapsedMilliseconds - $lastLoadPaceMonoMs) -lt 10000)
            $paceInfo = Get-ActivePaceInfo -IsLoadPace $isLoadPace -HotEc $hotEcNow -Config $cfg
            $paceTag = $paceInfo.Tag
            $curActivePollMs = $paceInfo.PollMs
            $activeDetail = $paceInfo.Detail
            $curTargetQuietMs = Get-ActiveQuietTargetMs -PhaseSynced $phaseSynced -LoadQuietMs $phaseQuietMs -IdleQuietMs $idlePhaseQuietMs -IsLoadPace $isLoadPace -HotEc $hotEcNow -VeryHotEc $veryHotEcNow

            Update-StatsSample -Tracker $statsTracker -Sample $activeTele -StateName "Active" -StateDetail $activeDetail -NowMonoMs $monoSw.ElapsedMilliseconds
            $effCoolMs = Get-EffectiveCooldownMs -Sample $activeTele -Config $cfg
            if (Test-SmartDemandHold -Sample $activeTele -Config $cfg) {
                $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
            } elseif ($cfg.Mode -eq "Smart" -and (($monoSw.ElapsedMilliseconds - $lastHighLoadMonoMs) -ge $effCoolMs)) {
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Write-Log ("ECO COOLDOWN: Load stayed low for {0}s (APU={1:F1}W, dGPU={2:F1}W, Batt={3:+0.00;-0.00;0.00}W). Closing PawnIO -> ECO STANDBY (0 EC traffic)." -f ([int]($effCoolMs / 1000)), $activeTele.SocWatts, $activeTele.DgpuWatts, $activeTele.BatteryRateWatts)
                $state = "EcoStandby"
                $bridge.Dispose()
                Reset-PhaseState
                $smartWakeStreak = 0
                $smartNoSensorStreak = 0
                $prevEffectiveDc = -1.0
                Publish-DaemonState -StateName "EcoStandby" -Detail "Idle / Light Load (0 EC calls)" -PhaseQuietMs $phaseQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false
                continue
            }

            # Phase 1: Read & classify IIN_HOST
            $checkEc04Now = (($activeTickCount % 20) -eq 0)
            $tickResult   = $null
            $lastTickErr  = $null

            for ($attempt = 1; $attempt -le $MaxReadRetries; $attempt++) {
                $checkEc04ThisAttempt = $checkEc04Now -or ($attempt -gt 1)
                $lastTickErr = $null

                try {
                    $sample = Invoke-WithEcLock -TimeoutMs 250 -Action {
                        $adpt = -1
                        if ($checkEc04ThisAttempt) {
                            $adpt = $bridge.ReadEcRam(0x04)
                            if ($adpt -ne $ExpectedEc04) {
                                return @{ Status = "NonBarrel"; Ec04 = $adpt }
                            }
                        }
                        $cur = [uint16]$bridge.ReadSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost)
                        $aligned = (([int]$cur -band 0x003F) -eq 0)
                        if ((-not $aligned) -or $cur -lt $MinStockRead -or $cur -gt $MaxStockRead) {
                            return @{ Status = "InsaneRead"; Cur = $cur; Ec04 = $adpt }
                        }
                        return @{ Status = "Valid"; Cur = $cur; Ec04 = $adpt }
                    }

                    if ($sample.Status -eq "NonBarrel") {
                        $tickResult = @{ Action = "NonBarrel"; Ec04 = $sample.Ec04 }
                    } elseif ($sample.Status -eq "InsaneRead") {
                        $tickResult = @{ Action = "InsaneRead"; Cur = $sample.Cur; Ec04 = $sample.Ec04 }
                    } elseif ($sample.Cur -eq $cfg.TargetWord) {
                        $allowDowngradeUntil = [uint16]0
                        $tickResult = @{ Action = "Held"; Cur = $sample.Cur }
                    } elseif ($sample.Cur -gt $cfg.TargetWord) {
                        if ($allowDowngradeUntil -ne 0 -and $sample.Cur -le $allowDowngradeUntil) {
                            $tickResult = @{ Action = "NeedsDowngrade"; Prev = $sample.Cur }
                        } else {
                            $tickResult = @{ Action = "GlitchRead"; Cur = $sample.Cur; Ec04 = $sample.Ec04 }
                        }
                    } else {
                        $dropVal = [uint16]$sample.Cur
                        if ($knownStockIin -gt 0 -and $sample.Cur -ne $knownStockIin) {
                            Start-Sleep -Milliseconds 15
                            $confirm = Invoke-WithEcLock -TimeoutMs 250 -Action {
                                [uint16]$bridge.ReadSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost)
                            }
                            if ($confirm -eq $cfg.TargetWord) {
                                $recoveredGlitchCount++
                                $tickResult = @{ Action = "Held"; Cur = $confirm }
                            } elseif ((([int]$confirm -band 0x003F) -eq 0) -and $confirm -ge $MinStockRead -and $confirm -lt $cfg.TargetWord) {
                                $knownStockIin = [uint16]$confirm
                                $tickResult = @{ Action = "NeedsWrite"; Prev = [uint16]$confirm }
                            } else {
                                $tickResult = @{ Action = "GlitchRead"; Cur = $confirm; Ec04 = $sample.Ec04 }
                            }
                        } else {
                            if ($knownStockIin -eq 0) {
                                $knownStockIin = $dropVal
                            }
                            $tickResult = @{ Action = "NeedsWrite"; Prev = $dropVal }
                        }
                    }
                } catch [EcBusyForOsException] {
                    $tickResult  = @{ Action = "EcBusyYield" }
                    $lastTickErr = $null
                    break
                } catch {
                    $lastTickErr = $_
                    $tickResult  = @{ Action = "TransientErr" }
                }

                if ($tickResult.Action -ne "InsaneRead" -and $tickResult.Action -ne "GlitchRead" -and $tickResult.Action -ne "TransientErr") {
                    if ($attempt -gt 1) {
                        $recoveredGlitchCount++
                    }
                    break
                }

                if ($attempt -lt $MaxReadRetries) {
                    Start-Sleep -Milliseconds $ReadRetryDelayMs
                    if ([SmbusIinEcBridgeV7]::GetAcLineStatus() -ne 1) {
                        $tickResult  = @{ Action = "AcUnplugged" }
                        $lastTickErr = $null
                        break
                    }
                }
            }

            if ($null -ne $lastTickErr) {
                throw $lastTickErr.Exception
            }

            if ($tickResult.Action -eq "EcBusyYield") {
                $recoveredGlitchCount++
                Start-Sleep -Milliseconds 250
                continue
            }

            # Phase 2: Execute write + verification once (outside read-retry loop)
            if ($tickResult.Action -eq "NeedsWrite" -or $tickResult.Action -eq "NeedsDowngrade") {
                $wRes = Invoke-WriteAndVerifyIin -TargetWord $cfg.TargetWord
                if ($wRes.AcUnplugged) {
                    $tickResult = @{ Action = "AcUnplugged" }
                } elseif (-not $wRes.Verified) {
                    throw ("Write verification failed for 0x{0:X4} (prev=0x{1:X4}, readback=0x{2:X4})." -f $cfg.TargetWord, $tickResult.Prev, $wRes.Readback)
                } else {
                    $allowDowngradeUntil = [uint16]0
                    $tickResult = @{ Action = "Reapplied"; Prev = $tickResult.Prev; Cur = $cfg.TargetWord; VerifyTries = $wRes.Attempts }
                }
            }

            $consecutiveErrors = 0
            $activeTickCount++

            if ($tickResult.Action -eq "AcUnplugged") {
                Write-Log "AC unplugged during check. Entering STANDBY (PawnIO closed, zero EC/SMBus traffic)."
                $state = "Standby"
                $bridge.Dispose()
                $lastStandbyEc04 = -2
                Reset-PhaseState
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail "On Battery (PawnIO CLOSED)" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Save-DaemonStats -Tracker $statsTracker -CurrentState "Standby" -CurrentDetail "On Battery"
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "NonBarrel") {
                Write-Log ("EC[0x04] changed to 0x{0:X2} (expected 0x06 stock 135W barrel profile). Entering STANDBY." -f $tickResult.Ec04) "WARN"
                $state = "Standby"
                $lastStandbyEc04 = $tickResult.Ec04
                Reset-PhaseState
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail ("Non-Barrel AC (EC04=0x{0:X2})" -f $tickResult.Ec04) -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "InsaneRead" -or $tickResult.Action -eq "GlitchRead") {
                $curAc = [SmbusIinEcBridgeV7]::GetAcLineStatus()
                $ec04Text = if ($tickResult.Ec04 -ge 0) { ("0x{0:X2}" -f $tickResult.Ec04) } else { "N/A" }
                Write-Log ("Unexpected IIN_HOST 0x{0:X4} ({1}) persisted across {2} reads (ACLine={3}, EC[0x04]={4}). Switching to STANDBY for re-verification." -f $tickResult.Cur, $tickResult.Action, $MaxReadRetries, $curAc, $ec04Text) "WARN"
                $state = "Standby"
                $lastStandbyEc04 = -2
                Reset-PhaseState
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail "Re-verifying Hardware" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Start-Sleep -Milliseconds 1000
                continue
            } elseif ($tickResult.Action -eq "Reapplied") {
                $reapplyCount++
                if ($tickResult.VerifyTries -gt 1) { $writeVerifyRetries += ($tickResult.VerifyTries - 1) }
                $lastKnownIin = [uint16]$cfg.TargetWord
                $reapplyNowMs = $monoSw.ElapsedMilliseconds

                # Update Phase-Locked self-calibrating EC reset interval tracker:
                # 1) Initial wake write (0x0CC0 -> target, $pollsSinceReapply == 0 while unsynced) happens at a
                #    random phase inside the EC's free-running ~5.4s timer -> never sleep blindly & never poison
                #    $resetIntervals with that random partial delta!
                # 2) Once we observe Held -> Reapplied ($pollsSinceReapply > 0), we are phase-synced to a real
                #    EC clock edge and can immediately use our learned $phaseQuietMs.
                if (-not $cfg.PhaseLockEnabled) {
                    $phaseQuietMs = 0
                    $idlePhaseQuietMs = 0
                    $phaseSynced = $false
                    $consecutiveEarlyResets = 0
                } elseif (-not $phaseSynced) {
                    if ($pollsSinceReapply -gt 0) {
                        $phaseSynced = $true
                        $lastReapplyMonoMs = $reapplyNowMs
                    } else {
                        $lastReapplyMonoMs = -1L
                    }
                } elseif ($lastReapplyMonoMs -ge 0) {
                    $deltaMs = [int]($reapplyNowMs - $lastReapplyMonoMs)
                    if ($didPhaseQuietSleep -and $pollsSinceReapply -eq 0 -and (-not $quietAbortedForDrain)) {
                        # Early EC reset occurred during quiet sleep (e.g. EC accelerated under high temps or transient jitter)
                        $consecutiveEarlyResets++
                        $baseSleep = if ($lastQuietElapsedMs -gt 0) { [Math]::Min($phaseQuietMs, $lastQuietElapsedMs) } else { $phaseQuietMs }
                        if (($consecutiveEarlyResets -ge 3) -or ($consecutiveEarlyResets -ge 2 -and ($hotEcNow -or $phaseQuietMs -le 1800))) {
                            $phaseQuietMs = 0
                            $idlePhaseQuietMs = 0
                            $resetIntervals.Clear()
                            $consecutiveEarlyResets = 0
                            Write-Log "EARLY EC RESET (consecutive): Resetting PhaseQuiet to 0ms to re-calibrate faster EC cadence cleanly." "WARN"
                        } elseif ($hotEcNow) {
                            $phaseQuietMs = [Math]::Max(0, [int]([Math]::Floor($baseSleep * 0.5)) - 400)
                            $idlePhaseQuietMs = $phaseQuietMs
                            $resetIntervals.Add([Math]::Max(1500, $phaseQuietMs + 1100))
                            while ($resetIntervals.Count -gt 30) { $resetIntervals.RemoveAt(0) }
                        } else {
                            # Cold/idle early reset: step down smoothly instead of triggering a 150 ms rapid-poll storm
                            $phaseQuietMs = if ($baseSleep -le 1800) { [Math]::Max(0, $baseSleep - 600) } else { [Math]::Max(1500, $baseSleep - 800) }
                            $idlePhaseQuietMs = $phaseQuietMs
                            $resetIntervals.Add([Math]::Max(1500, $phaseQuietMs + 1100))
                            while ($resetIntervals.Count -gt 30) { $resetIntervals.RemoveAt(0) }
                        }
                        $lastReapplyMonoMs = $reapplyNowMs
                    } elseif ($deltaMs -ge 1500 -and $deltaMs -le 15000) {
                        if (-not $quietAbortedForDrain) {
                            $consecutiveEarlyResets = 0
                        }
                        # Subtract modest Idle-pace poll uncertainty (~1/3 of IdlePoll) so idle polling never drifts high or drags PhaseQuiet artificially low
                        $idleSub = if ($lastPollUsedIdlePace) { [Math]::Min([Math]::Max(0, $cfg.IdlePollIntervalMs - 50), [int][Math]::Floor($cfg.IdlePollIntervalMs / 3.0)) } else { 0 }
                        $calDelta = [Math]::Max(1500, $deltaMs - $idleSub)
                        $resetIntervals.Add($calDelta)
                        # Remember recent window over 30 cycles (~2.5 min): outlier-resistant 2nd-min when cold, strict min when hot/early-reset
                        while ($resetIntervals.Count -gt 30) { $resetIntervals.RemoveAt(0) }
                        if ($resetIntervals.Count -ge 2) {
                            $useStrictMin = $hotEcNow -or $veryHotEcNow -or ($consecutiveEarlyResets -gt 0)
                            $minObs = Get-PhaseCalibrationBaselineMs -Intervals $resetIntervals -UseStrictMin $useStrictMin
                            $calcQuiet = $minObs - 1100
                            if ($calcQuiet -lt 1000) { $calcQuiet = 0 }
                            elseif ($calcQuiet -gt 3800) { $calcQuiet = 3800 }
                            $calcIdle = $minObs - 750
                            if ($calcIdle -lt 1000) { $calcIdle = 0 }
                            elseif ($calcIdle -gt 4200) { $calcIdle = 4200 }
                            $phaseQuietMs = $calcQuiet
                            $idlePhaseQuietMs = [Math]::Max($calcQuiet, $calcIdle)
                        }
                        $lastReapplyMonoMs = $reapplyNowMs
                    } else {
                        $lastReapplyMonoMs = $reapplyNowMs
                    }
                } else {
                    $lastReapplyMonoMs = $reapplyNowMs
                }
                $pollsSinceReapply = 0
                $didPhaseQuietSleep = $false
                $quietAbortedForDrain = $false
                $lastQuietElapsedMs = 0
                $lastPollUsedIdlePace = $false

                # Recompute effective quiet window after calibration update
                $targetQuietMs = Get-ActiveQuietTargetMs -PhaseSynced $phaseSynced -LoadQuietMs $phaseQuietMs -IdleQuietMs $idlePhaseQuietMs -IsLoadPace $isLoadPace -HotEc $hotEcNow -VeryHotEc $veryHotEcNow

                if ($logNextEnforce) {
                    $enforcedDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
                    $syncTag = if ($phaseSynced) { "synced" } else { "syncing" }
                    Write-Log ("Enforced IIN_HOST: 0x{0:X4} -> 0x{1:X4} ({2}) [verified try #{3}, reapply #{4}, pace={5}({6}ms), phaseQuiet={7}ms, {8}]" -f $tickResult.Prev, $cfg.TargetWord, $enforcedDesc, $tickResult.VerifyTries, $reapplyCount, $paceTag, $curActivePollMs, $targetQuietMs, $syncTag)
                    $logNextEnforce = $false
                }
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                $lastPublishedPaceTag = $paceTag
                Publish-DaemonState -StateName "Active" -Detail $activeDetail -PhaseQuietMs $targetQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace $paceTag -ActivePollMs $curActivePollMs

                # Phase-Locked silent sleep (ZERO EC / PawnIO calls!) ONLY once synced to a true EC clock edge
                if ($phaseSynced -and $cfg.PhaseLockEnabled -and $targetQuietMs -ge 1000) {
                    $didPhaseQuietSleep = $true
                    $quietStartMs = $monoSw.ElapsedMilliseconds
                    $quietStartRemMwh = [uint32]$activeTele.RemainingCapacityMwh
                    $quietEndMs = $quietStartMs + $targetQuietMs
                    while ($monoSw.ElapsedMilliseconds -lt $quietEndMs) {
                        $rem = [int]($quietEndMs - $monoSw.ElapsedMilliseconds)
                        if ($rem -le 0) { break }
                        Start-Sleep -Milliseconds ([Math]::Min(150, $rem))
                        if (Test-StopRequested) { break }
                        if ([SmbusIinEcBridgeV7]::GetAcLineStatus() -ne 1) { break }
                        if ($cfg.EventShieldEnabled -and ($null -ne $eventShield)) {
                            $eventShield.PollTransitions()
                            $qReason = ""; $qRem = 0
                            if ($eventShield.IsPaused([ref]$qReason, [ref]$qRem)) {
                                # Immediately break out so top of loop closes PawnIO right now!
                                break
                            }
                        }
                        $qTele = $telemetry.Sample()
                        $qHotNow = Test-ThermalAggressiveZone -Sample $qTele
                        $qVeryHotNow = Test-ThermalVeryHotZone -Sample $qTele
                        $qEffDc = Get-EffectiveDcWatts -Sample $qTele
                        $qWantsLoad = ($cfg.Mode -ne "AlwaysOn") -or (Test-ActiveLoadPace -Sample $qTele -PrevEffectiveDc $prevActiveEffDc)
                        if ((-not $isLoadPace) -and $qWantsLoad) {
                            $isLoadPace = $true
                            $lastLoadPaceMonoMs = $monoSw.ElapsedMilliseconds
                            $quietEndMs = [Math]::Min($quietEndMs, $quietStartMs + $phaseQuietMs)
                        } elseif ($qWantsLoad) {
                            $lastLoadPaceMonoMs = $monoSw.ElapsedMilliseconds
                        }
                        if ($qVeryHotNow) {
                            $quietEndMs = [Math]::Min($quietEndMs, $quietStartMs + [Math]::Min($phaseQuietMs, 1200))
                        } elseif ($qHotNow) {
                            $quietEndMs = [Math]::Min($quietEndMs, $quietStartMs + [Math]::Min($phaseQuietMs, 2000))
                        }
                        $qPaceInfo = Get-ActivePaceInfo -IsLoadPace $isLoadPace -HotEc $qHotNow -Config $cfg
                        $prevActiveEffDc = $qEffDc
                        Update-StatsSample -Tracker $statsTracker -Sample $qTele -StateName "Active" -StateDetail $qPaceInfo.Detail -NowMonoMs $monoSw.ElapsedMilliseconds
                        $remDropped = ($quietStartRemMwh -gt 0 -and $qTele.RemainingCapacityMwh -gt 0 -and ($qTele.RemainingCapacityMwh + 40) -lt $quietStartRemMwh)
                        if ($qTele.BatteryDischarging -or ($qTele.DischargeWatts -ge 0.15) -or $remDropped) {
                            # Safety net: real battery drain (rate OR >=40 mWh drop) -> abort sleep & remember shorter window!
                            $phaseQuietMs = [Math]::Max(0, $phaseQuietMs - 1400)
                            $idlePhaseQuietMs = $phaseQuietMs
                            $resetIntervals.Add([Math]::Max(1500, $phaseQuietMs + 1100))
                            while ($resetIntervals.Count -gt 30) { $resetIntervals.RemoveAt(0) }
                            $quietAbortedForDrain = $true
                            $didPhaseQuietSleep = $false
                            break
                        }
                        $qCoolMs = Get-EffectiveCooldownMs -Sample $qTele -Config $cfg
                        if (Test-SmartDemandHold -Sample $qTele -Config $cfg) {
                            $lastHighLoadMonoMs = $monoSw.ElapsedMilliseconds
                        } elseif ($cfg.Mode -eq "Smart" -and (($monoSw.ElapsedMilliseconds - $lastHighLoadMonoMs) -ge $qCoolMs)) {
                            break
                        }
                    }
                    $lastQuietElapsedMs = [int]($monoSw.ElapsedMilliseconds - $quietStartMs)
                    continue
                }
            } elseif ($tickResult.Action -eq "Held") {
                $lastKnownIin = [uint16]$tickResult.Cur
                $pollsSinceReapply++
                if ($paceTag -ne $lastPublishedPaceTag) {
                    $lastPublishedPaceTag = $paceTag
                    $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                    Publish-DaemonState -StateName "Active" -Detail $activeDetail -PhaseQuietMs $curTargetQuietMs -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $true -Pace $paceTag -ActivePollMs $curActivePollMs
                }
            }

            if (($monoSw.ElapsedMilliseconds - $lastStatusLogMs) -ge ($StatusIntervalSec * 1000)) {
                $lastStatusLogMs = $monoSw.ElapsedMilliseconds
                $liveDesc = Format-ApproxWatts -WordVal $lastKnownIin
                $stTele   = $telemetry.Sample()
                $shCount  = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Write-Log ("STATUS: State=Active, Mode={0}, Pace={1}({2}ms), Profile={3}, IIN_HOST=0x{4:X4} ({5}), PhaseQuiet={6}ms, APU={7:F1}W, dGPU={8:F1}W, Batt={9:+0.00;-0.00;0.00}W, EstDC={10:F1}W, Reapplies={11}, SmartWakes={12}, ShieldPauses={13}, RecoveredGlitches={14}" -f $cfg.Mode, $paceTag, $curActivePollMs, $cfg.Profile, $lastKnownIin, $liveDesc, $curTargetQuietMs, $stTele.SocWatts, $stTele.DgpuWatts, $stTele.BatteryRateWatts, $stTele.EstimatedDcWatts, $reapplyCount, $smartWakeCount, $shCount, $recoveredGlitchCount)
            }

            if ($isLoadPace -or ($cfg.Mode -ne "AlwaysOn") -or ($cfg.IdlePollIntervalMs -le $cfg.PollIntervalMs)) {
                $lastPollUsedIdlePace = $false
                Start-Sleep -Milliseconds $cfg.PollIntervalMs
            } else {
                # Interruptible Idle Pace wait (500 ms total, zero-EC telemetry check every <=100 ms):
                # Any 3D launch, load spike, thermal jump, discharge, or >=40 mWh drop wakes immediately!
                $lastPollUsedIdlePace = $true
                $waitEndMs = $monoSw.ElapsedMilliseconds + $cfg.IdlePollIntervalMs
                $idleStartRemMwh = [uint32]$activeTele.RemainingCapacityMwh
                while ($monoSw.ElapsedMilliseconds -lt $waitEndMs) {
                    $remWait = [int]($waitEndMs - $monoSw.ElapsedMilliseconds)
                    if ($remWait -le 0) { break }
                    Start-Sleep -Milliseconds ([Math]::Min(100, $remWait))
                    if (Test-StopRequested) { break }
                    if ([SmbusIinEcBridgeV7]::GetAcLineStatus() -ne 1) { break }
                    if ($cfg.EventShieldEnabled -and ($null -ne $eventShield)) {
                        $eventShield.PollTransitions()
                        $wReason = ""; $wRem = 0
                        if ($eventShield.IsPaused([ref]$wReason, [ref]$wRem)) { break }
                    }
                    $wTele = $telemetry.Sample()
                    $wHotNow = Test-ThermalAggressiveZone -Sample $wTele
                    $wEscalate = Test-ActiveLoadPace -Sample $wTele -PrevEffectiveDc $prevActiveEffDc
                    $wRemDrop = ($idleStartRemMwh -gt 0 -and $wTele.RemainingCapacityMwh -gt 0 -and ($wTele.RemainingCapacityMwh + 40) -lt $idleStartRemMwh)
                    $prevActiveEffDc = Get-EffectiveDcWatts -Sample $wTele
                    $wPaceInfo = Get-ActivePaceInfo -IsLoadPace ($wEscalate -or $wRemDrop) -HotEc $wHotNow -Config $cfg
                    Update-StatsSample -Tracker $statsTracker -Sample $wTele -StateName "Active" -StateDetail $wPaceInfo.Detail -NowMonoMs $monoSw.ElapsedMilliseconds
                    if ($wEscalate -or $wRemDrop) {
                        $lastLoadPaceMonoMs = $monoSw.ElapsedMilliseconds
                        $isLoadPace = $true
                        $lastPollUsedIdlePace = $false
                        break
                    }
                }
            }
        } catch [EcBusyForOsException] {
            $recoveredGlitchCount++
            Start-Sleep -Milliseconds 250
        } catch {
            $consecutiveErrors++
            if (($monoSw.ElapsedMilliseconds - $lastErrorLogMs) -ge 10000) {
                Write-Log ("Transient SMBus/EC error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                $lastErrorLogMs = $monoSw.ElapsedMilliseconds
            }
            if ($consecutiveErrors -eq 5 -or $consecutiveErrors -eq 12) {
                Write-Log "Re-opening PawnIO handle after repeated SMBus errors..." "WARN"
                try { $bridge.OpenAndLoad($blobBytes) } catch { }
            }
            if ($consecutiveErrors -ge 20) {
                Write-Log "20 consecutive SMBus/EC errors reached; switching to STANDBY and re-verifying hardware." "ERROR"
                $state = "Standby"
                $bridge.Dispose()
                $lastStandbyEc04 = -2
                $consecutiveErrors = 0
                Reset-PhaseState
                $shCount = if ($null -ne $eventShield) { $eventShield.PauseEventCount } else { 0 }
                Publish-DaemonState -StateName "Standby" -Detail "Error Recovery Standby" -Reapplies $reapplyCount -SmartWakes $smartWakeCount -ShieldPauses $shCount -PawnIoOpen $false -Pace "Standby" -ActivePollMs $cfg.StandbyIntervalMs
                Save-DaemonStats -Tracker $statsTracker -CurrentState "Standby" -CurrentDetail "Error Recovery Standby"
                Start-Sleep -Milliseconds 2000
                continue
            }
            Start-Sleep -Milliseconds 500
        }
    }
} catch {
    Write-Log ("FATAL: " + $_.Exception.Message) "ERROR"
    exit 1
} finally {
    if ((-not $DiagnosticOnly) -and ($null -ne $statsTracker)) {
        try { Save-DaemonStats -Tracker $statsTracker -CurrentState "Stopped" -CurrentDetail "Daemon Stopped" } catch { }
    }
    if ($null -ne $eventShield) { $eventShield.Dispose() }
    if ($null -ne $telemetry)   { $telemetry.Dispose() }
    if ($null -ne $bridge)      { $bridge.Dispose() }
    if (-not $DiagnosticOnly) {
        if (Test-Path $PidFile)      { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path $StateFile)    { Remove-Item -Path $StateFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
    }
    if ($null -ne $ecMutex) { $ecMutex.Dispose() }
    if ($null -ne $daemonMutex) {
        if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
        $daemonMutex.Dispose()
    }
}
