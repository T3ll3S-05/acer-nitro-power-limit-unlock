# smbus_iin_daemon.ps1
# Version: 0.3.2-fork (based on upstream v0.3.0)
# SmbusIinFix - Compal EC SMBus SMPR Charger IC IIN_HOST Watchdog
# Targets Acer Nitro ANV16-42 / ANV16-61 / ANV17-41 / ANV17-61 (KH62H / KH62K)
# and Intel Compal variants (ANV16S-71 $KH63U / ANV16-71 $KH62T).
# Keeps TI BQ24780S Charger IC IIN_HOST (reg 0x3F) raised via EC SMBus (SMPR 0x08/0x09)
# using PawnIO + signed LpcACPIEC.bin (Core Isolation / Memory Integrity compatible).
#
# Hardware facts verified on live ANV16-42 (KH62H) & ANV16S-71 ($KH63U):
#   - SMBus channel 0, Charger IC slave 0x12 (7-bit 0x09):
#       0xFE (Manufacturer ID) = 0x0040 (Texas Instruments)
#       0xFF (Device ID)       = 0x0038 (TI BQ24780S / BQ2478x)
#   - Sense resistor Rac = 5 mOhm -> Effective input current = 2 x IIN_HOST register value:
#       0x0CC0 (3264) x 2 = 6528 mA (~127 W DC @ 19.5 V; EC stock 135 W profile)
#       0x0F00 (3840) x 2 = 7680 mA (~150 W DC @ 19.5 V; 150W conservative profile, min 180 W brick)
#       0x1000 (4096) x 2 = 8192 mA (~160 W DC @ 19.5 V; 160W balanced default, min 180 W brick)
#       0x1100 (4352) x 2 = 8704 mA (~170 W DC @ 19.5 V; 170W max for 180 W bricks / slim ANV16S-71)
#       0x1200 (4608) x 2 = 9216 mA (~180 W DC @ 19.5 V; 180W max cap, REQUIRES 230 W barrel brick)
#   - Hard ceiling = 0x1200 (~180 W DC). Profiles >180 W (e.g. 230 W) are strictly blocked to protect
#     135 W-class motherboard DC-in stages, input MOSFETs, and Rac sense resistors.
#   - AC presence is read from Windows GetSystemPowerStatus() (ACLine=1).
#   - EC[0x04] stays at stock 0x06 (EC's stock 135 W barrel profile, NOT a wattage sensor)
#     so EC never drops to the ~60 W fallback.

param(
    [string]$ConfigPath = "",
    [switch]$DiagnosticOnly,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ScriptVersion       = "0.3.2-fork"
$UpstreamBaseVersion = "0.3.0"

$InstallDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) {
    $ConfigPath = Join-Path $InstallDir "config.json"
}
$BlobPath       = Join-Path $InstallDir "LpcACPIEC.bin"
$LogFile        = Join-Path $InstallDir "smbus_iin_daemon.log"
$PidFile        = Join-Path $InstallDir "smbus_iin_daemon.pid"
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

function Ensure-LpcAcpiEcBlob {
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
        StandbyIntervalMs      = 1500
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
        if ($null -ne $raw.StandbyIntervalMs)      { $cfg.StandbyIntervalMs      = [int]$raw.StandbyIntervalMs }
        if ($null -ne $raw.AllowUnsupportedModel)  { $cfg.AllowUnsupportedModel  = [bool]$raw.AllowUnsupportedModel }
        if ($null -ne $raw.AllowHighPowerOverride) { $cfg.AllowHighPowerOverride = [bool]$raw.AllowHighPowerOverride }
    }

    # Legacy v0.2.0 migration ("180W" label used to map to 0x1100 -> real 170W)
    if ($cfg.Profile -eq "180W" -and $cfg.TargetWord -eq [uint16]0x1100) {
        $cfg.Profile = "170W"
    }
    # Normalize known standard words so Profile label always matches TargetWord
    $cfg.Profile = Get-ProfileNameFromWord -WordVal $cfg.TargetWord -FallbackName $cfg.Profile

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
        if ($daemonMutex -ne $null) {
            if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
            $daemonMutex.Dispose()
        }
        exit 11
    }

    $blobBytes = Ensure-LpcAcpiEcBlob
} catch {
    Write-Log ("FATAL (startup): " + $_.Exception.Message) "ERROR"
    if ($daemonMutex -ne $null) {
        if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
        $daemonMutex.Dispose()
    }
    exit 1
}

if (-not ("SmbusIinEcBridgeV5" -as [type])) {
    $cs = @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class EcBusyForOsException : Exception {
    public byte EcStatus { get; private set; }
    public EcBusyForOsException(byte status)
        : base(string.Format("EC port busy for OS/ACPI (status=0x{0:X2}); yielding politely.", status)) {
        EcStatus = status;
    }
}

public sealed class SmbusIinEcBridgeV5 : IDisposable {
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
    private static readonly byte[] SmStatusAddrs  = new byte[] { 0x60, 0x61 };
    private static readonly byte[] SmReadOutAddrs = new byte[] { 0x62, 0x63, 0x64, 0x65 };
    private static readonly byte[] SmEchoAddrs    = new byte[] { 0x62, 0x63 };

    // Bits in EC status port 0x66 indicating OS/ACPI.sys or NitroSense WMI owns the EC:
    // 0x01=OBF (unread OS data), 0x02=IBF (EC consuming OS byte), 0x10=BURST (OS in burst), 0x20=SCI_EVT (pending OS query)
    private const byte EcBusyMask = 0x33;

    private IntPtr _h = IntPtr.Zero;
    private readonly ulong[] _in1 = new ulong[1];
    private readonly ulong[] _in2 = new ulong[2];
    private readonly ulong[] _out1 = new ulong[1];
    private readonly UIntPtr _sz1 = new UIntPtr(1);
    private readonly UIntPtr _sz2 = new UIntPtr(2);
    private readonly byte[] _buf2 = new byte[2];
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
            throw new Exception(string.Format("pawnio_open_win32 failed: 0x{0:X8}", hr));
        }
        _h = h;
        hr = PawnLoad(_h, blob, new UIntPtr((ulong)blob.Length));
        if (hr < 0) {
            Dispose();
            throw new Exception(string.Format("pawnio_load_win32 failed: 0x{0:X8}", hr));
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
        if (hr < 0) throw new Exception(string.Format("ioctl_pio_read(0x{0:X2}) failed: 0x{1:X8}", port, hr));
        return (byte)_out1[0];
    }

    private void WritePort(ushort port, byte val) {
        EnsureHandle();
        _in2[0] = port; _in2[1] = val;
        UIntPtr ret;
        int hr = PawnExecute(_h, "ioctl_pio_write", _in2, _sz2, _out1, UIntPtr.Zero, out ret);
        if (hr < 0) throw new Exception(string.Format("ioctl_pio_write(0x{0:X2},0x{1:X2}) failed: 0x{2:X8}", port, val, hr));
    }

    private bool WaitIbfClear(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x02) == 0) return true;
        }
        return false;
    }

    private bool WaitObfSet(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x01) != 0) return true;
        }
        return false;
    }

    // Politely wait until ACPI.sys / NitroSense is NOT actively using EC ports 0x62/0x66.
    // NEVER steals OBF data from 0x62 (which causes ACPI EventID 15 and DPC desyncs).
    private void WaitEcPortQuiet(int maxWaitMs) {
        Stopwatch sw = Stopwatch.StartNew();
        while (true) {
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & EcBusyMask) == 0) {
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
        if (!WaitIbfClear(600)) return false;
        WritePort(0x66, 0x82);
        if (WaitObfSet(120)) ReadPort(0x62);
        return true;
    }

    private void ExitBurstSafe() {
        try {
            if (_h != IntPtr.Zero && WaitIbfClear(400)) {
                WritePort(0x66, 0x83);
                WaitIbfClear(400);
            }
        } catch { }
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
                    if (ready && WaitIbfClear(600)) {
                        WritePort(0x66, 0x80);
                        if (WaitIbfClear(600)) {
                            WritePort(0x62, addr);
                            if (WaitObfSet(1000)) {
                                return ReadPort(0x62);
                            }
                        }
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

    public bool ReadEcRamBlock(byte[] addrs, byte[] dest) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 4; attempt++) {
                WaitEcPortQuiet(40);
                bool useBurst = (attempt % 2) == 1;
                bool inBurst = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    bool ok = true;
                    if (useBurst) {
                        if (BeginBurst()) { inBurst = true; }
                        else { ok = false; }
                    }
                    for (int k = 0; ok && k < addrs.Length; k++) {
                        if (!WaitIbfClear(600)) { ok = false; break; }
                        WritePort(0x66, 0x80);
                        if (!WaitIbfClear(600)) { ok = false; break; }
                        WritePort(0x62, addrs[k]);
                        if (!WaitObfSet(1000)) { ok = false; break; }
                        dest[k] = ReadPort(0x62);
                    }
                    if (ok) return true;
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                Thread.Sleep(2);
            }
            return false;
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    public void WriteEcRam(byte addr, byte val) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 4; attempt++) {
                WaitEcPortQuiet(40);
                bool inBurst = false;
                bool wrote = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    if (BeginBurst()) {
                        inBurst = true;
                        if (WaitIbfClear(600)) {
                            WritePort(0x66, 0x81);
                            if (WaitIbfClear(600)) {
                                WritePort(0x62, addr);
                                if (WaitIbfClear(600)) {
                                    WritePort(0x62, val);
                                    WaitIbfClear(600);
                                    wrote = true;
                                }
                            }
                        }
                    }
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                if (wrote) return;
                Thread.Sleep(2);
            }
            throw new Exception(string.Format("WriteEcRam(0x{0:X2},0x{1:X2}) failed (lastStatus=0x{2:X2})", addr, val, LastStatus));
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    private void WriteEcRamBatch(byte[] addrs, byte[] vals) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 3; attempt++) {
                WaitEcPortQuiet(40);
                bool inBurst = false;
                bool ok = false;
                try {
                    Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
                    if (BeginBurst()) {
                        inBurst = true;
                        ok = true;
                        for (int k = 0; k < addrs.Length; k++) {
                            if (!WaitIbfClear(600)) { ok = false; break; }
                            WritePort(0x66, 0x81);
                            if (!WaitIbfClear(600)) { ok = false; break; }
                            WritePort(0x62, addrs[k]);
                            if (!WaitIbfClear(600)) { ok = false; break; }
                            WritePort(0x62, vals[k]);
                        }
                        WaitIbfClear(600);
                    }
                } finally {
                    if (inBurst) ExitBurstSafe();
                    Thread.CurrentThread.Priority = prev;
                }
                if (ok) return;
                Thread.Sleep(2);
            }
        } finally { Thread.CurrentThread.Priority = prev; }

        for (int k = 0; k < addrs.Length; k++) {
            WriteEcRam(addrs[k], vals[k]);
        }
    }

    private void WaitSmprIdle() {
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < 250) {
            int v = ReadEcRam(0x60);
            if (v == 0x00) return;
            Thread.Sleep(4);
        }
        throw new Exception(string.Format("EC SMBus SMPR (0x60) stayed busy: 0x{0:X2}", ReadEcRam(0x60)));
    }

    private byte WaitSmstDone() {
        // Give the 100 kHz SMBus transaction ~3 ms to complete before the first status read
        // (avoids dozens of redundant burst polls colliding with ACPI.sys / NitroSense)
        Thread.Sleep(3);
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < 350) {
            if (ReadEcRamBlock(SmStatusAddrs, _buf2)) {
                byte pr = _buf2[0];
                byte st = _buf2[1];
                if (pr == 0x00 && (st & 0xDF) != 0) return st;
            }
            Thread.Sleep(3);
        }
        int lastPr = ReadEcRam(0x60);
        int lastSt = ReadEcRam(0x61);
        throw new Exception(string.Format("EC SMBus timed out: SMPR(0x60)=0x{0:X2}, SMST(0x61)=0x{1:X2}", lastPr, lastSt));
    }

    private static void CheckEcho(byte echoSlave, byte echoReg, byte slave, byte regCmd, string opName) {
        if ((echoSlave != 0x00 && echoSlave != slave) || (echoReg != 0x00 && echoReg != regCmd)) {
            throw new Exception(string.Format("SMBus {0} mailbox contention: expected slave=0x{1:X2}/reg=0x{2:X2}, observed slave=0x{3:X2}/reg=0x{4:X2}", opName, slave, regCmd, echoSlave, echoReg));
        }
    }

    public ushort ReadSmbusWord(byte ch, byte slave, byte regCmd) {
        WaitSmprIdle();
        _readVals[0] = 0x00; _readVals[1] = 0x00; _readVals[2] = 0x00;
        _readVals[3] = slave; _readVals[4] = regCmd; _readVals[5] = ch;
        _readVals[6] = 0x02; _readVals[7] = 0x09;
        WriteEcRamBatch(ReadAddrs, _readVals);
        byte st = WaitSmstDone();
        if (st != 0x80) {
            throw new Exception(string.Format("SMBus ReadWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2})", st, ch, slave, regCmd));
        }
        // Single atomic 4-byte burst read for 0x62(slave), 0x63(reg), 0x64(lo), 0x65(hi)
        if (!ReadEcRamBlock(SmReadOutAddrs, _buf4)) {
            throw new Exception("Timeout reading SMBus response mailbox (0x62..0x65).");
        }
        CheckEcho(_buf4[0], _buf4[1], slave, regCmd, "ReadWord");
        return (ushort)(((int)_buf4[3] << 8) | (int)_buf4[2]);
    }

    public void WriteSmbusWord(byte ch, byte slave, byte regCmd, ushort wordVal) {
        byte lo = (byte)(wordVal & 0xFF);
        byte hi = (byte)((wordVal >> 8) & 0xFF);
        WaitSmprIdle();
        _writeVals[0] = 0x00; _writeVals[1] = slave; _writeVals[2] = regCmd;
        _writeVals[3] = ch;   _writeVals[4] = 0x02;  _writeVals[5] = lo;
        _writeVals[6] = hi;   _writeVals[7] = 0x08;
        WriteEcRamBatch(WriteAddrs, _writeVals);
        byte st = WaitSmstDone();
        if (st != 0x80) {
            throw new Exception(string.Format("SMBus WriteWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2}, val=0x{4:X4})", st, ch, slave, regCmd, wordVal));
        }
        if (ReadEcRamBlock(SmEchoAddrs, _buf2)) {
            CheckEcho(_buf2[0], _buf2[1], slave, regCmd, "WriteWord");
        }
    }
}
"@
    Add-Type -TypeDefinition $cs
}

$ecMutex = New-SharedMutex -Name "Global\Access_EC"
$bridge  = New-Object SmbusIinEcBridgeV5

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
        if ([SmbusIinEcBridgeV5]::GetAcLineStatus() -ne 1) {
            return @{ Verified = $false; AcUnplugged = $true; Attempts = $try; Readback = [uint16]0 }
        }

        try {
            Invoke-WithEcLock -TimeoutMs 500 -Action {
                $bridge.WriteSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost, $TargetWord)
            }
            Start-Sleep -Milliseconds 10

            $rb = Invoke-SmbusReadWithRetry -Reg $RegIinHost -Validator { param($v) $v -eq $TargetWord } -Retries 2
            $lastReadback = [uint16]$rb.Value
            if ($rb.Value -eq $TargetWord) {
                return @{ Verified = $true; AcUnplugged = $false; Attempts = $try; Readback = $rb.Value }
            }
            Write-Log ("Write verification mismatch on attempt #{0}: wrote 0x{1:X4}, read back 0x{2:X4}; retrying..." -f $try, $TargetWord, $rb.Value) "WARN"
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

    $pwr    = [SmbusIinEcBridgeV5]::GetPowerSnapshot()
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
        Write-Log ("DIAG PASSED (v{0}): Model={1}, Target profile={2} (0x{3:X4} = {4}), Poll={5}ms." -f $ScriptVersion, $modelGuidance.Chassis, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.PollIntervalMs)
        if ($cfg.TargetWord -gt $modelGuidance.Max180BrickWord) {
            Write-Log "SAFETY NOTICE: Current target (>170W) REQUIRES a 230W barrel adapter (~180 W DC leaves minimal OCP margin on a 180W brick)." "WARN"
        } else {
            Write-Log "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Verify at least a 180W barrel adapter is physically connected." "WARN"
        }
        exit 0
    }

    # Only clear stale stop.flag left over before startup; abort if user already requested stop
    if (Test-StopRequested) {
        Write-Log "Stop signal already pending during startup. Exiting cleanly."
        exit 0
    }
    Set-Content -Path $PidFile -Value $PID -Encoding ASCII -Force

    Write-Log ("DAEMON STARTED (v{0}, PID={1}): Profile={2}, Target=0x{3:X4} ({4}), ActivePoll={5}ms, StandbyPoll={6}ms" -f $ScriptVersion, $PID, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.PollIntervalMs, $cfg.StandbyIntervalMs)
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

    $state                = if ($diag.OnBarrelAc) { "Active" } else { "Standby" }
    $activeTickCount      = 0
    $consecutiveErrors    = 0
    $reapplyCount         = 0
    $recoveredGlitchCount = 0
    $lastStandbyEc04      = -2
    $lastKnownIin         = [uint16]$diag.Iin
    $knownStockIin        = if ($diag.OnBarrelAc -and $diag.Iin -lt $cfg.TargetWord) { [uint16]$diag.Iin } else { [uint16]0 }
    $allowDowngradeUntil  = if ($diag.OnBarrelAc -and $diag.Iin -gt $cfg.TargetWord -and $diag.Iin -le $MaxSafeTarget) { [uint16]$diag.Iin } else { [uint16]0 }
    $logNextEnforce       = $true

    if ($state -eq "Standby") {
        Write-Log "Initial state: STANDBY (waiting for AC online and stock 135W barrel profile, EC[0x04]=0x06)."
    }

    while ($true) {
        if (Test-StopRequested) {
            Write-Log "Stop signal received. Shutting down daemon cleanly."
            break
        }

        $nowWallUtc = [DateTime]::UtcNow
        $nowMonoMs  = $monoSw.ElapsedMilliseconds
        $wallJumpS  = ($nowWallUtc - $lastWallUtc).TotalSeconds
        $monoJumpS  = ($nowMonoMs - $lastMonoMs) / 1000.0
        $lastWallUtc = $nowWallUtc
        $lastMonoMs  = $nowMonoMs

        # True sleep/hibernate resume shows wall-clock jump > 10s while monotonic tick either jumped or diverged from wall clock
        if ($wallJumpS -gt 10.0 -or $monoJumpS -gt 10.0) {
            Write-Log ("Power resume / suspend gap detected (wall={0:N1}s, mono={1:N1}s). Re-initializing PawnIO and re-verifying hardware..." -f $wallJumpS, $monoJumpS)
            for ($w = 0; $w -lt 20; $w++) {
                if (Test-StopRequested) { break }
                Start-Sleep -Milliseconds 100
            }
            if (Test-StopRequested) { break }
            try {
                Open-PawnIoWithRetry -MaxAttempts 5 -DelayMs 1000
                $resumeDiag = Invoke-HardwareDiagnostic -RequireAcCheck
                $state = if ($resumeDiag.OnBarrelAc) { "Active" } else { "Standby" }
                $lastStandbyEc04 = -2
                $lastKnownIin = [uint16]$resumeDiag.Iin
                if ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -lt $cfg.TargetWord) {
                    $knownStockIin = [uint16]$resumeDiag.Iin
                } elseif ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -gt $cfg.TargetWord -and $resumeDiag.Iin -le $MaxSafeTarget) {
                    $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$resumeDiag.Iin)
                }
                $consecutiveErrors = 0
                $activeTickCount = 0
                $logNextEnforce = $true
                $lastStatusLogMs = $monoSw.ElapsedMilliseconds
            } catch {
                Write-Log ("Post-resume diagnostic failed: " + $_.Exception.Message) "ERROR"
                $state = "Standby"
                $lastStandbyEc04 = -2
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
                        $targetChanged = ($newCfg.TargetWord -ne $oldTarget)
                        $cfg = $newCfg
                        $cfgLastWrite = $wt
                        if ($targetChanged) {
                            $logNextEnforce = $true
                            if ($cfg.TargetWord -lt $oldTarget) {
                                $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$oldTarget)
                            }
                        }
                        $newTargetDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
                        Write-Log ("CONFIG RELOADED: Profile={0}, Target=0x{1:X4} ({2}), ActivePoll={3}ms, StandbyPoll={4}ms" -f $cfg.Profile, $cfg.TargetWord, $newTargetDesc, $cfg.PollIntervalMs, $cfg.StandbyIntervalMs)
                    } catch {
                        Write-Log ("Config reload rejected (keeping previous config): " + $_.Exception.Message) "WARN"
                    }
                }
            }
        }

        $acLine = [SmbusIinEcBridgeV5]::GetAcLineStatus()

        if ($acLine -ne 1) {
            if ($state -ne "Standby") {
                Write-Log ("AC unplugged (ACLine={0}). Entering STANDBY (writes paused, zero SMBus traffic)." -f $acLine)
                $state = "Standby"
                $consecutiveErrors = 0
            }
            $lastStandbyEc04 = -2
            Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
            continue
        }

        if ($state -eq "Standby") {
            # Ensure PawnIO handle is open before reading EC[0x04]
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

            # Lightweight EC[0x04] check ONLY (zero SMBus traffic while on USB-C PD or non-barrel AC!)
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
                }
                $consecutiveErrors = 0
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            }

            # Barrel AC detected (ACLine=1, EC[0x04]=0x06): wait briefly for EC/charger negotiation then run full verification
            for ($w = 0; $w -lt 12; $w++) {
                if (Test-StopRequested) { break }
                Start-Sleep -Milliseconds 100
            }
            if (Test-StopRequested) { break }
            if ([SmbusIinEcBridgeV5]::GetAcLineStatus() -ne 1) { continue }

            try {
                $plugDiag = Invoke-HardwareDiagnostic
                if ($plugDiag.OnBarrelAc) {
                    Write-Log ("Barrel AC active (ACLine=1, EC[0x04]=0x06 [stock 135W profile], IIN_HOST=0x{0:X4}). Resuming ACTIVE enforcement -> 0x{1:X4}." -f $plugDiag.Iin, $cfg.TargetWord)
                    $state = "Active"
                    $lastStandbyEc04 = -2
                    $lastKnownIin = [uint16]$plugDiag.Iin
                    if ($plugDiag.Iin -lt $cfg.TargetWord) {
                        $knownStockIin = [uint16]$plugDiag.Iin
                    } elseif ($plugDiag.Iin -gt $cfg.TargetWord -and $plugDiag.Iin -le $MaxSafeTarget) {
                        $allowDowngradeUntil = [Math]::Max([uint16]$allowDowngradeUntil, [uint16]$plugDiag.Iin)
                    }
                    $consecutiveErrors = 0
                    $activeTickCount = 0
                    $logNextEnforce = $true
                    $lastStatusLogMs = $monoSw.ElapsedMilliseconds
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

        try {
            if (-not $bridge.IsOpen) {
                Open-PawnIoWithRetry -MaxAttempts 3 -DelayMs 500
            }

            # Phase 1: Read & classify IIN_HOST (retry reads cleanly without amplifying write attempts)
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
                                # Update learned stock value when confirmed across two reads (prevents permanent extra reads after profile switches)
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
                    # OS/ACPI.sys or NitroSense is actively using EC ports 0x62/0x66 -> yield politely without fighting it!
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
                    if ([SmbusIinEcBridgeV5]::GetAcLineStatus() -ne 1) {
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
                # Pause briefly to let NitroSense / ACPI.sys finish its EC transaction cleanly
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
                Write-Log "AC unplugged during check. Entering STANDBY (writes paused, zero SMBus traffic)."
                $state = "Standby"
                $lastStandbyEc04 = -2
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "NonBarrel") {
                Write-Log ("EC[0x04] changed to 0x{0:X2} (expected 0x06 stock 135W barrel profile). Entering STANDBY." -f $tickResult.Ec04) "WARN"
                $state = "Standby"
                $lastStandbyEc04 = $tickResult.Ec04
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "InsaneRead" -or $tickResult.Action -eq "GlitchRead") {
                $curAc = [SmbusIinEcBridgeV5]::GetAcLineStatus()
                $ec04Text = if ($tickResult.Ec04 -ge 0) { ("0x{0:X2}" -f $tickResult.Ec04) } else { "N/A" }
                Write-Log ("Unexpected IIN_HOST 0x{0:X4} ({1}) persisted across {2} reads (ACLine={3}, EC[0x04]={4}; possible SMBus contention or adapter transition). Switching to STANDBY for re-verification." -f $tickResult.Cur, $tickResult.Action, $MaxReadRetries, $curAc, $ec04Text) "WARN"
                $state = "Standby"
                $lastStandbyEc04 = -2
                Start-Sleep -Milliseconds 1000
                continue
            } elseif ($tickResult.Action -eq "Reapplied") {
                $reapplyCount++
                $lastKnownIin = [uint16]$cfg.TargetWord
                if ($logNextEnforce) {
                    $enforcedDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
                    Write-Log ("Enforced IIN_HOST: 0x{0:X4} -> 0x{1:X4} ({2}) [verified try #{3}, reapply #{4}]" -f $tickResult.Prev, $cfg.TargetWord, $enforcedDesc, $tickResult.VerifyTries, $reapplyCount)
                    $logNextEnforce = $false
                }
            } elseif ($tickResult.Action -eq "Held") {
                $lastKnownIin = [uint16]$tickResult.Cur
            }

            if (($monoSw.ElapsedMilliseconds - $lastStatusLogMs) -ge ($StatusIntervalSec * 1000)) {
                $lastStatusLogMs = $monoSw.ElapsedMilliseconds
                $liveDesc = Format-ApproxWatts -WordVal $lastKnownIin
                Write-Log ("STATUS: State=Active, Profile={0}, IIN_HOST=0x{1:X4} ({2}), Target=0x{3:X4}, Poll={4}ms, Reapplies={5}, RecoveredGlitches={6}" -f $cfg.Profile, $lastKnownIin, $liveDesc, $cfg.TargetWord, $cfg.PollIntervalMs, $reapplyCount, $recoveredGlitchCount)
            }

            Start-Sleep -Milliseconds $cfg.PollIntervalMs
        } catch [EcBusyForOsException] {
            # Phase 2 write saw OS/ACPI.sys or NitroSense active on EC -> yield cleanly without escalating error count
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
                $lastStandbyEc04 = -2
                $consecutiveErrors = 0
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
    if ($bridge -ne $null) { $bridge.Dispose() }
    if (-not $DiagnosticOnly) {
        if (Test-Path $PidFile)      { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
    }
    if ($ecMutex -ne $null) { $ecMutex.Dispose() }
    if ($daemonMutex -ne $null) {
        if ($daemonOwned) { try { $daemonMutex.ReleaseMutex() } catch { } }
        $daemonMutex.Dispose()
    }
}
