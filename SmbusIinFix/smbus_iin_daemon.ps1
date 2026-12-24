# smbus_iin_daemon.ps1
# Version: 0.3.0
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
#       0x1000 (4096) x 2 = 8192 mA (~160 W DC @ 19.5 V; default 160W profile)
#       0x1100 (4352) x 2 = 8704 mA (~170 W DC @ 19.5 V; optional 170W profile, leaves ~10 W OCP margin on 180 W bricks)
#       0x1200 (4608) x 2 = 9216 mA (~180 W DC @ 19.5 V; optional 180W profile, for 230 W barrel adapters)
#   - AC presence is read from Windows GetSystemPowerStatus() (ACLine=1).
#   - EC[0x04] stays at stock 0x06 (EC's stock 135 W barrel profile, NOT a wattage sensor)
#     so EC never drops to the ~60 W fallback.
#   - EC timer refreshes 0x3F back to 0x0CC0 periodically (~4-5 s on KH62H, ~5.4-7.9 s on $KH63U);
#     fixed 150 ms active polling + atomic Burst SMBus bridge + write readback verification keeps it raised cleanly.

param(
    [string]$ConfigPath = "C:\ProgramData\SmbusIinFix\config.json",
    [switch]$DiagnosticOnly,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ScriptVersion = "0.3.0"

$InstallDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$BlobPath       = Join-Path $InstallDir "LpcACPIEC.bin"
$LogFile        = Join-Path $InstallDir "smbus_iin_daemon.log"
$PidFile        = Join-Path $InstallDir "smbus_iin_daemon.pid"
$StopFlagFile   = Join-Path $InstallDir "stop.flag"

# Hardware constants (Compal EC SMPR / TI BQ24780S with 5 mOhm Rac)
[byte]$SmbusChannel    = 0x00
[byte]$ChargerSlave    = 0x12
[byte]$RegMfgId        = 0xFE
[byte]$RegDevId        = 0xFF
[byte]$RegIinHost      = 0x3F
[uint16]$ExpectedMfgId = 0x0040
[uint16]$ExpectedDevId = 0x0038
[byte]$ExpectedEc04    = 0x06

# Hard safety bounds for 5 mOhm shunt (0x0C00 = 6144 mA / ~120 W .. 0x1200 = 9216 mA / ~180 W @ 19.5 V)
[uint16]$MinSafeTarget = 0x0C00
[uint16]$MaxSafeTarget = 0x1200
[uint16]$MinStockRead  = 0x0800
[uint16]$MaxStockRead  = 0x1200

# Retry, verification, and periodic telemetry settings
$DefaultPollMs       = 150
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
    try {
        if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 524288)) {
            $oldLog = Join-Path $InstallDir "smbus_iin_daemon.old.log"
            Move-Item -Path $LogFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
        }
        Add-Content -Path $LogFile -Value $line -ErrorAction SilentlyContinue
    } catch { }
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
    param([bool]$AllowOverride = $false, [bool]$IsReadOnlyDiag = $false)
    $info = Get-AcerNitroVariantInfo
    $varText = if ($info.Variant) { $info.Variant } else { "UNKNOWN" }
    Write-Log ("SYSTEM: Model='{0}', BaseBoard='{1}', BIOS='{2}', DetectedVariant='{3}'" -f $info.Model, $info.BaseBoard, $info.BiosVer, $varText)

    $supported  = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
    $useHook    = @("ANV16-41")
    $useActp    = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
    $factory180 = @("ANV16-A31")

    if ($info.Variant -in $supported) { return }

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
    } elseif ($IsReadOnlyDiag) {
        Write-Log ("VARIANT WARNING (read-only diagnostic): " + $reason) "WARN"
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
    $reg = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO" -Name InstallLocation -ErrorAction SilentlyContinue
    if ($reg -and $reg.InstallLocation) {
        $p = Join-Path $reg.InstallLocation "PawnIOLib.dll"
        if (Test-Path $p) { return $p }
    }
    $pf86 = ${env:ProgramFiles(x86)}
    $candidates = @(
        (Join-Path $InstallDir "PawnIOLib.dll"),
        (Join-Path $env:ProgramFiles "PawnIO\PawnIOLib.dll"),
        (Join-Path $pf86 "PawnIO\PawnIOLib.dll"),
        "C:\Program Files\PawnIO\PawnIOLib.dll"
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

function Ensure-LpcAcpiEcBlob {
    if (Test-Path $BlobPath) { return }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $subBin = Get-ChildItem -Path $InstallDir -Filter "LpcACPIEC.bin" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($subBin) {
        Copy-Item -Path $subBin.FullName -Destination $BlobPath -Force
        return
    }
    Write-Log "LpcACPIEC.bin not found locally; downloading official signed module (0.2.12)..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $zipUrl = "https://github.com/namazso/PawnIO.Modules/releases/download/0.2.12/release_0_2_12.zip"
    $tmpZip = Join-Path $env:TEMP ("PawnIO_Modules_" + [Guid]::NewGuid().ToString("N") + ".zip")
    try {
        Invoke-WebRequest -Uri $zipUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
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

function Read-Config {
    param([string]$Path)
    $cfg = @{
        Profile               = "160W"
        TargetWord            = [uint16]0x1000
        PollIntervalMs        = $DefaultPollMs
        StandbyIntervalMs     = 1500
        AllowUnsupportedModel = $false
    }
    if (Test-Path $Path) {
        $raw = Get-Content -Path $Path -Raw | ConvertFrom-Json
        if ($raw.Profile) { $cfg.Profile = [string]$raw.Profile }
        if ($null -ne $raw.TargetWord) {
            if ($raw.TargetWord -is [string] -and $raw.TargetWord.StartsWith("0x", [System.StringComparison]::OrdinalIgnoreCase)) {
                $cfg.TargetWord = [uint16][Convert]::ToUInt16($raw.TargetWord, 16)
            } else {
                $cfg.TargetWord = [uint16]$raw.TargetWord
            }
        }
        if ($null -ne $raw.PollIntervalMs)        { $cfg.PollIntervalMs        = [int]$raw.PollIntervalMs }
        if ($null -ne $raw.StandbyIntervalMs)     { $cfg.StandbyIntervalMs     = [int]$raw.StandbyIntervalMs }
        if ($null -ne $raw.AllowUnsupportedModel) { $cfg.AllowUnsupportedModel = [bool]$raw.AllowUnsupportedModel }
    }

    if ($cfg.Profile -eq "180W" -and $cfg.TargetWord -eq [uint16]0x1100) {
        $cfg.Profile = "170W"
    }

    if (([int]$cfg.TargetWord -band 0x003F) -ne 0) {
        throw ("Invalid TargetWord 0x{0:X4}: lower 6 bits must be 0." -f $cfg.TargetWord)
    }
    if ($cfg.TargetWord -lt $MinSafeTarget -or $cfg.TargetWord -gt $MaxSafeTarget) {
        throw ("TargetWord 0x{0:X4} is outside safe 5 mOhm shunt range (0x{1:X4}..0x{2:X4})." -f $cfg.TargetWord, $MinSafeTarget, $MaxSafeTarget)
    }
    if ($cfg.PollIntervalMs -lt 25 -or $cfg.PollIntervalMs -gt 2000) {
        $cfg.PollIntervalMs = $DefaultPollMs
    }
    if ($cfg.StandbyIntervalMs -lt 500 -or $cfg.StandbyIntervalMs -gt 10000) {
        $cfg.StandbyIntervalMs = 1500
    }
    return $cfg
}

if (-not (Test-IsAdministrator)) {
    Write-Log "Administrator / SYSTEM privileges are required." "ERROR"
    exit 10
}

$libPath = Get-PawnIoDllPath
if (-not $libPath) {
    Write-Log "PawnIOLib.dll not found. Install PawnIO from https://pawnio.eu first." "ERROR"
    exit 11
}

Ensure-LpcAcpiEcBlob
$blobBytes = [System.IO.File]::ReadAllBytes($BlobPath)

if (-not ("SmbusIinEcBridgeV3" -as [type])) {
    $cs = @"
using System;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class SmbusIinEcBridgeV3 : IDisposable {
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

    private static readonly byte[] ReadAddrs  = new byte[] { 0x64, 0x65, 0x61, 0x62, 0x63, 0x88, 0x84, 0x60 };
    private static readonly byte[] WriteAddrs = new byte[] { 0x61, 0x62, 0x63, 0x88, 0x84, 0x64, 0x65, 0x60 };

    private IntPtr _h = IntPtr.Zero;
    private readonly ulong[] _in1 = new ulong[1];
    private readonly ulong[] _in2 = new ulong[2];
    private readonly ulong[] _out1 = new ulong[1];
    private readonly UIntPtr _sz1 = new UIntPtr(1);
    private readonly UIntPtr _sz2 = new UIntPtr(2);
    public byte LastStatus { get; private set; }

    public static int GetAcLineStatus() {
        SYSTEM_POWER_STATUS s;
        if (!GetSystemPowerStatus(out s)) return -1;
        return (int)s.ACLineStatus;
    }

    public void OpenAndLoad(byte[] blob) {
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

    private byte ReadPort(ushort port) {
        _in1[0] = port;
        UIntPtr ret;
        int hr = PawnExecute(_h, "ioctl_pio_read", _in1, _sz1, _out1, _sz1, out ret);
        if (hr < 0) throw new Exception(string.Format("ioctl_pio_read(0x{0:X2}) failed: 0x{1:X8}", port, hr));
        return (byte)_out1[0];
    }

    private void WritePort(ushort port, byte val) {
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

    public int ReadEcRam(byte addr) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            Thread.CurrentThread.Priority = ThreadPriority.Highest;
            for (int attempt = 1; attempt <= 20; attempt++) {
                bool useBurst = (attempt % 2) == 1;
                if ((ReadPort(0x66) & 0x01) != 0) ReadPort(0x62);
                if (useBurst) {
                    if (!WaitIbfClear(800)) continue;
                    WritePort(0x66, 0x82);
                    if (WaitObfSet(80)) ReadPort(0x62);
                }
                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x66, 0x80);
                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x62, addr);
                if (WaitObfSet(1200)) {
                    byte val = ReadPort(0x62);
                    if (useBurst) { WaitIbfClear(400); WritePort(0x66, 0x83); }
                    return val;
                }
                if (useBurst) { WaitIbfClear(400); WritePort(0x66, 0x83); }
            }
            return -1;
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    public int ReadEcRamPair(byte addr0, byte addr1) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            Thread.CurrentThread.Priority = ThreadPriority.Highest;
            for (int attempt = 1; attempt <= 12; attempt++) {
                bool useBurst = (attempt % 2) == 1;
                if ((ReadPort(0x66) & 0x01) != 0) ReadPort(0x62);
                if (useBurst) {
                    if (!WaitIbfClear(800)) continue;
                    WritePort(0x66, 0x82);
                    if (WaitObfSet(80)) ReadPort(0x62);
                }
                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x66, 0x80);
                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x62, addr0);
                if (!WaitObfSet(1200)) { if (useBurst) { WaitIbfClear(400); WritePort(0x66, 0x83); } continue; }
                byte b0 = ReadPort(0x62);

                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x66, 0x80);
                if (!WaitIbfClear(800)) { if (useBurst) { WaitIbfClear(200); WritePort(0x66, 0x83); } continue; }
                WritePort(0x62, addr1);
                if (!WaitObfSet(1200)) { if (useBurst) { WaitIbfClear(400); WritePort(0x66, 0x83); } continue; }
                byte b1 = ReadPort(0x62);

                if (useBurst) { WaitIbfClear(400); WritePort(0x66, 0x83); }
                return ((int)b1 << 8) | (int)b0;
            }
            return -1;
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    public void WriteEcRam(byte addr, byte val) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            Thread.CurrentThread.Priority = ThreadPriority.Highest;
            for (int attempt = 1; attempt <= 10; attempt++) {
                if ((ReadPort(0x66) & 0x01) != 0) ReadPort(0x62);
                if (!WaitIbfClear(800)) continue;
                WritePort(0x66, 0x82);
                if (WaitObfSet(80)) ReadPort(0x62);
                if (!WaitIbfClear(800)) { WaitIbfClear(200); WritePort(0x66, 0x83); continue; }
                WritePort(0x66, 0x81);
                if (!WaitIbfClear(800)) { WaitIbfClear(200); WritePort(0x66, 0x83); continue; }
                WritePort(0x62, addr);
                if (!WaitIbfClear(800)) { WaitIbfClear(200); WritePort(0x66, 0x83); continue; }
                WritePort(0x62, val);
                WaitIbfClear(800);
                WritePort(0x66, 0x83);
                WaitIbfClear(400);
                return;
            }
            throw new Exception(string.Format("WriteEcRam(0x{0:X2},0x{1:X2}) failed (lastStatus=0x{2:X2})", addr, val, LastStatus));
        } finally { Thread.CurrentThread.Priority = prev; }
    }

    private void WriteEcRamBatch(byte[] addrs, byte[] vals) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            Thread.CurrentThread.Priority = ThreadPriority.Highest;
            for (int attempt = 1; attempt <= 3; attempt++) {
                if ((ReadPort(0x66) & 0x01) != 0) ReadPort(0x62);
                if (!WaitIbfClear(800)) continue;
                WritePort(0x66, 0x82);
                if (WaitObfSet(80)) ReadPort(0x62);

                bool ok = true;
                for (int k = 0; k < addrs.Length; k++) {
                    if (!WaitIbfClear(800)) { ok = false; break; }
                    WritePort(0x66, 0x81);
                    if (!WaitIbfClear(800)) { ok = false; break; }
                    WritePort(0x62, addrs[k]);
                    if (!WaitIbfClear(800)) { ok = false; break; }
                    WritePort(0x62, vals[k]);
                }
                WaitIbfClear(800);
                WritePort(0x66, 0x83);
                WaitIbfClear(400);
                if (ok) return;
            }
        } finally { Thread.CurrentThread.Priority = prev; }

        for (int k = 0; k < addrs.Length; k++) {
            WriteEcRam(addrs[k], vals[k]);
        }
    }

    private void WaitSmprIdle() {
        for (int i = 0; i < 50; i++) {
            int v = ReadEcRam(0x60);
            if (v == 0x00) return;
            Thread.Sleep(5);
        }
        throw new Exception(string.Format("EC SMBus SMPR (0x60) stayed busy: 0x{0:X2}", ReadEcRam(0x60)));
    }

    private byte WaitSmstDone() {
        for (int i = 0; i < 150; i++) {
            int pair = ReadEcRamPair(0x60, 0x61);
            if (pair >= 0) {
                byte pr = (byte)(pair & 0xFF);
                byte st = (byte)((pair >> 8) & 0xFF);
                if (pr == 0x00 && (st & 0xDF) != 0) return st;
            }
            Thread.Sleep(2);
        }
        int lastPr = ReadEcRam(0x60);
        int lastSt = ReadEcRam(0x61);
        throw new Exception(string.Format("EC SMBus timed out: SMPR(0x60)=0x{0:X2}, SMST(0x61)=0x{1:X2}", lastPr, lastSt));
    }

    private void VerifyMailboxNotClobbered(byte slave, byte regCmd, string opName) {
        int echo = ReadEcRamPair(0x62, 0x63);
        if (echo >= 0) {
            byte echoSlave = (byte)(echo & 0xFF);
            byte echoReg   = (byte)((echo >> 8) & 0xFF);
            if ((echoSlave != 0x00 && echoSlave != slave) || (echoReg != 0x00 && echoReg != regCmd)) {
                throw new Exception(string.Format("SMBus {0} mailbox contention: expected slave=0x{1:X2}/reg=0x{2:X2}, observed slave=0x{3:X2}/reg=0x{4:X2}", opName, slave, regCmd, echoSlave, echoReg));
            }
        }
    }

    public ushort ReadSmbusWord(byte ch, byte slave, byte regCmd) {
        WaitSmprIdle();
        byte[] vals = new byte[] { 0x00, 0x00, 0x00, slave, regCmd, ch, 0x02, 0x09 };
        WriteEcRamBatch(ReadAddrs, vals);
        byte st = WaitSmstDone();
        if (st != 0x80) {
            throw new Exception(string.Format("SMBus ReadWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2})", st, ch, slave, regCmd));
        }
        int word = ReadEcRamPair(0x64, 0x65);
        if (word < 0) throw new Exception("Timeout reading SMD0 (0x64:0x65).");
        VerifyMailboxNotClobbered(slave, regCmd, "ReadWord");
        return (ushort)word;
    }

    public void WriteSmbusWord(byte ch, byte slave, byte regCmd, ushort wordVal) {
        byte lo = (byte)(wordVal & 0xFF);
        byte hi = (byte)((wordVal >> 8) & 0xFF);
        WaitSmprIdle();
        byte[] vals = new byte[] { 0x00, slave, regCmd, ch, 0x02, lo, hi, 0x08 };
        WriteEcRamBatch(WriteAddrs, vals);
        byte st = WaitSmstDone();
        if (st != 0x80) {
            throw new Exception(string.Format("SMBus WriteWord failed: SMST=0x{0:X2} (ch={1}, slave=0x{2:X2}, reg=0x{3:X2}, val=0x{4:X4})", st, ch, slave, regCmd, wordVal));
        }
        VerifyMailboxNotClobbered(slave, regCmd, "WriteWord");
    }
}
"@
    Add-Type -TypeDefinition $cs
}

# Single-instance guard for daemon mode (skipped for -DiagnosticOnly)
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
        Write-Log "Another SmbusIinFix daemon instance is already running. Exiting duplicate." "INFO"
        $daemonMutex.Dispose()
        exit 0
    }
}

$ecMutex = New-SharedMutex -Name "Global\Access_EC"
$bridge  = New-Object SmbusIinEcBridgeV3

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
    $lastErr = $null

    for ($try = 1; $try -le $MaxWriteVerifyTries; $try++) {
        try {
            Invoke-WithEcLock -TimeoutMs 400 -Action {
                $bridge.WriteSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost, $TargetWord)
            }
            Start-Sleep -Milliseconds 10

            $rb = Invoke-SmbusReadWithRetry -Reg $RegIinHost -Validator { param($v) $v -eq $TargetWord } -Retries 2
            if ($rb.Value -eq $TargetWord) {
                return @{ Verified = $true; Attempts = $try; Readback = $rb.Value }
            }
            Write-Log ("Write verification mismatch on attempt #{0}: wrote 0x{1:X4}, read back 0x{2:X4}; retrying..." -f $try, $TargetWord, $rb.Value) "WARN"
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
    return @{ Verified = $false; Attempts = $MaxWriteVerifyTries; Readback = [uint16]0 }
}

function Invoke-HardwareDiagnostic {
    param([switch]$RequireAcCheck)
    $acLine = [SmbusIinEcBridgeV3]::GetAcLineStatus()

    $ec04 = -1
    for ($i = 1; $i -le 3; $i++) {
        $ec04 = Invoke-WithEcLock -TimeoutMs 1500 -Action { return [int]$bridge.ReadEcRam(0x04) }
        if ($ec04 -ge 0) { break }
        Start-Sleep -Milliseconds $ReadRetryDelayMs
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

    $iinInfo = Format-ApproxWatts -WordVal $iinVal
    Write-Log ("DIAG: ACLine={0}, EC[0x04]=0x{1:X2}, MfgID=0x{2:X4}, DevID=0x{3:X4}, IIN_HOST=0x{4:X4} ({5})" -f $acLine, $ec04, $mfgRes.Value, $devRes.Value, $iinVal, $iinInfo)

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
    } elseif ($RequireAcCheck) {
        Write-Log ("DIAG NOTE: Not currently on stock 135W barrel profile (ACLine={0}, EC[0x04]=0x{1:X2}). Hardware ID verified; loop will stay in Standby until barrel AC is plugged in." -f $acLine, $ec04) "WARN"
    }

    return @{
        Passed     = $true
        AcLine     = $acLine
        OnBarrelAc = $onBarrelAc
        MfgId      = $mfgRes.Value
        DevId      = $devRes.Value
        Ec04       = $ec04
        Iin        = $iinVal
    }
}

try {
    $cfg = Read-Config -Path $ConfigPath
    $cfgLastWrite = if (Test-Path $ConfigPath) { (Get-Item $ConfigPath).LastWriteTimeUtc } else { [DateTime]::MinValue }

    # Extra safety guard: verify laptop model variant via CIM/WMI before touching EC/SMBus
    Assert-SmbusVariantCompatibility -AllowOverride:($Force.IsPresent -or $cfg.AllowUnsupportedModel) -IsReadOnlyDiag:$DiagnosticOnly.IsPresent

    $bridge.OpenAndLoad($blobBytes)

    # Mandatory startup hardware diagnostic
    $diag = Invoke-HardwareDiagnostic -RequireAcCheck

    $targetDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
    if ($DiagnosticOnly) {
        Write-Log ("DIAG PASSED (v{0}): Target profile={1} (0x{2:X4} = {3}), Poll={4}ms." -f $ScriptVersion, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.PollIntervalMs)
        Write-Log "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Verify a 180W or 230W barrel adapter is physically connected before running enforcement." "WARN"
        exit 0
    }

    if (Test-Path $StopFlagFile) { Remove-Item -Path $StopFlagFile -Force -ErrorAction SilentlyContinue }
    Set-Content -Path $PidFile -Value $PID -Encoding ASCII -Force

    Write-Log ("DAEMON STARTED (v{0}, PID={1}): Profile={2}, Target=0x{3:X4} ({4}), ActivePoll={5}ms, StandbyPoll={6}ms" -f $ScriptVersion, $PID, $cfg.Profile, $cfg.TargetWord, $targetDesc, $cfg.PollIntervalMs, $cfg.StandbyIntervalMs)
    Write-Log "SAFETY NOTICE: EC[0x04]=0x06 only reflects the EC's stock 135W barrel profile (not a wattage sensor). Make sure a 180W or 230W barrel adapter is physically connected (do NOT use the stock 135W brick with 160W/170W/180W profiles; use a 230W adapter for 180W)." "WARN"

    $state                = if ($diag.OnBarrelAc) { "Active" } else { "Standby" }
    $lastTickUtc          = [DateTime]::UtcNow
    $lastConfigCheck      = [DateTime]::UtcNow
    $lastStatusLogUtc     = [DateTime]::UtcNow
    $lastErrorLogUtc      = [DateTime]::MinValue
    $activeTickCount      = 0
    $consecutiveErrors    = 0
    $reapplyCount         = 0
    $recoveredGlitchCount = 0
    $lastKnownIin         = [uint16]$diag.Iin
    $knownStockIin        = if ($diag.OnBarrelAc -and $diag.Iin -lt $cfg.TargetWord) { [uint16]$diag.Iin } else { [uint16]0 }
    $allowDowngradeFrom   = if ($diag.OnBarrelAc -and $diag.Iin -gt $cfg.TargetWord -and $diag.Iin -le $MaxSafeTarget) { [uint16]$diag.Iin } else { [uint16]0 }
    $logNextEnforce       = $true

    if ($state -eq "Standby") {
        Write-Log "Initial state: STANDBY (waiting for AC online and stock 135W barrel profile, EC[0x04]=0x06)."
    }

    while ($true) {
        if (Test-Path $StopFlagFile) {
            Write-Log "Stop signal received. Shutting down daemon cleanly."
            break
        }

        $nowUtc = [DateTime]::UtcNow

        if (($nowUtc - $lastTickUtc).TotalSeconds -gt 10.0) {
            Write-Log ("Power resume / clock jump detected ({0:N1}s). Re-initializing PawnIO and re-running diagnostics..." -f ($nowUtc - $lastTickUtc).TotalSeconds)
            Start-Sleep -Milliseconds 2000
            try {
                $bridge.OpenAndLoad($blobBytes)
                $resumeDiag = Invoke-HardwareDiagnostic -RequireAcCheck
                $state = if ($resumeDiag.OnBarrelAc) { "Active" } else { "Standby" }
                $lastKnownIin = [uint16]$resumeDiag.Iin
                if ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -lt $cfg.TargetWord) {
                    $knownStockIin = [uint16]$resumeDiag.Iin
                } elseif ($resumeDiag.OnBarrelAc -and $resumeDiag.Iin -gt $cfg.TargetWord -and $resumeDiag.Iin -le $MaxSafeTarget) {
                    $allowDowngradeFrom = [uint16]$resumeDiag.Iin
                }
                $consecutiveErrors = 0
                $activeTickCount = 0
                $logNextEnforce = $true
                $lastStatusLogUtc = [DateTime]::UtcNow
            } catch {
                Write-Log ("Post-resume diagnostic failed: " + $_.Exception.Message) "ERROR"
                $state = "Standby"
                Start-Sleep -Milliseconds 1500
            }
        }
        $lastTickUtc = [DateTime]::UtcNow

        if (($nowUtc - $lastConfigCheck).TotalSeconds -ge 2.0) {
            $lastConfigCheck = $nowUtc
            if (Test-Path $ConfigPath) {
                $wt = (Get-Item $ConfigPath).LastWriteTimeUtc
                if ($wt -ne $cfgLastWrite) {
                    try {
                        $newCfg = Read-Config -Path $ConfigPath
                        $oldTarget = [uint16]$cfg.TargetWord
                        $targetChanged = ($newCfg.TargetWord -ne $oldTarget)
                        $cfg = $newCfg
                        $cfgLastWrite = $wt
                        if ($targetChanged) {
                            $logNextEnforce = $true
                            if ($cfg.TargetWord -lt $oldTarget) {
                                $allowDowngradeFrom = $oldTarget
                            }
                        }
                        $newTargetDesc = Format-ApproxWatts -WordVal $cfg.TargetWord
                        Write-Log ("CONFIG RELOADED: Profile={0}, Target=0x{1:X4} ({2}), ActivePoll={3}ms" -f $cfg.Profile, $cfg.TargetWord, $newTargetDesc, $cfg.PollIntervalMs)
                    } catch {
                        Write-Log ("Config reload rejected (keeping previous config): " + $_.Exception.Message) "WARN"
                    }
                }
            }
        }

        $acLine = [SmbusIinEcBridgeV3]::GetAcLineStatus()

        if ($acLine -ne 1) {
            if ($state -ne "Standby") {
                Write-Log ("AC unplugged (ACLine={0}). Entering STANDBY (writes paused)." -f $acLine)
                $state = "Standby"
                $consecutiveErrors = 0
            }
            Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
            continue
        }

        if ($state -eq "Standby") {
            Start-Sleep -Milliseconds 1500
            if (Test-Path $StopFlagFile) { break }
            if ([SmbusIinEcBridgeV3]::GetAcLineStatus() -ne 1) { continue }

            try {
                $plugDiag = Invoke-HardwareDiagnostic
                if ($plugDiag.OnBarrelAc) {
                    Write-Log ("Barrel AC active (ACLine=1, EC[0x04]=0x06 [stock 135W profile], IIN_HOST=0x{0:X4}). Resuming ACTIVE enforcement -> 0x{1:X4}." -f $plugDiag.Iin, $cfg.TargetWord)
                    $state = "Active"
                    $lastKnownIin = [uint16]$plugDiag.Iin
                    if ($plugDiag.Iin -lt $cfg.TargetWord) {
                        $knownStockIin = [uint16]$plugDiag.Iin
                    } elseif ($plugDiag.Iin -gt $cfg.TargetWord -and $plugDiag.Iin -le $MaxSafeTarget) {
                        $allowDowngradeFrom = [uint16]$plugDiag.Iin
                    }
                    $consecutiveErrors = 0
                    $activeTickCount = 0
                    $logNextEnforce = $true
                    $lastStatusLogUtc = [DateTime]::UtcNow
                } else {
                    Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                    continue
                }
            } catch {
                $consecutiveErrors++
                if (($nowUtc - $lastErrorLogUtc).TotalSeconds -ge 10.0) {
                    Write-Log ("Plug-in verification error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                    $lastErrorLogUtc = $nowUtc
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
                        $allowDowngradeFrom = [uint16]0
                        $tickResult = @{ Action = "Held"; Cur = $sample.Cur }
                    } elseif ($sample.Cur -gt $cfg.TargetWord) {
                        if ($allowDowngradeFrom -ne 0 -and $sample.Cur -eq $allowDowngradeFrom) {
                            $wRes = Invoke-WriteAndVerifyIin -TargetWord $cfg.TargetWord
                            if (-not $wRes.Verified) {
                                throw ("Downgrade write verification failed for 0x{0:X4}." -f $cfg.TargetWord)
                            }
                            $allowDowngradeFrom = [uint16]0
                            $tickResult = @{ Action = "Reapplied"; Prev = $sample.Cur; Cur = $cfg.TargetWord; VerifyTries = $wRes.Attempts }
                        } else {
                            $tickResult = @{ Action = "GlitchRead"; Cur = $sample.Cur; Ec04 = $sample.Ec04 }
                        }
                    } else {
                        $confirmedDrop = $false
                        $dropVal       = [uint16]$sample.Cur

                        if ($knownStockIin -gt 0 -and $sample.Cur -ne $knownStockIin) {
                            Start-Sleep -Milliseconds 15
                            $confirm = Invoke-WithEcLock -TimeoutMs 250 -Action {
                                [uint16]$bridge.ReadSmbusWord($SmbusChannel, $ChargerSlave, $RegIinHost)
                            }
                            if ($confirm -eq $cfg.TargetWord) {
                                $recoveredGlitchCount++
                                $tickResult = @{ Action = "Held"; Cur = $confirm }
                            } elseif ((([int]$confirm -band 0x003F) -eq 0) -and $confirm -ge $MinStockRead -and $confirm -lt $cfg.TargetWord) {
                                $dropVal       = [uint16]$confirm
                                $confirmedDrop = $true
                            } else {
                                $tickResult = @{ Action = "GlitchRead"; Cur = $confirm; Ec04 = $sample.Ec04 }
                            }
                        } else {
                            $confirmedDrop = $true
                        }

                        if ($confirmedDrop) {
                            if ($knownStockIin -eq 0) {
                                $knownStockIin = [uint16]$dropVal
                            }
                            $wRes = Invoke-WriteAndVerifyIin -TargetWord $cfg.TargetWord
                            if (-not $wRes.Verified) {
                                throw ("Write verification failed for 0x{0:X4} (prev=0x{1:X4})." -f $cfg.TargetWord, $dropVal)
                            }
                            $allowDowngradeFrom = [uint16]0
                            $tickResult = @{ Action = "Reapplied"; Prev = $dropVal; Cur = $cfg.TargetWord; VerifyTries = $wRes.Attempts }
                        }
                    }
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
                    if ([SmbusIinEcBridgeV3]::GetAcLineStatus() -ne 1) {
                        $tickResult  = @{ Action = "AcUnplugged" }
                        $lastTickErr = $null
                        break
                    }
                }
            }

            if ($null -ne $lastTickErr) {
                throw $lastTickErr.Exception
            }

            $consecutiveErrors = 0
            $activeTickCount++

            if ($tickResult.Action -eq "AcUnplugged") {
                Write-Log "AC unplugged during retry check. Entering STANDBY (writes paused)."
                $state = "Standby"
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "NonBarrel") {
                Write-Log ("EC[0x04] changed to 0x{0:X2} (expected 0x06 stock 135W barrel profile). Entering STANDBY." -f $tickResult.Ec04) "WARN"
                $state = "Standby"
                Start-Sleep -Milliseconds $cfg.StandbyIntervalMs
                continue
            } elseif ($tickResult.Action -eq "InsaneRead" -or $tickResult.Action -eq "GlitchRead") {
                $curAc = [SmbusIinEcBridgeV3]::GetAcLineStatus()
                $ec04Text = if ($tickResult.Ec04 -ge 0) { ("0x{0:X2}" -f $tickResult.Ec04) } else { "N/A" }
                Write-Log ("Unexpected IIN_HOST 0x{0:X4} ({1}) persisted across {2} reads (ACLine={3}, EC[0x04]={4}; possible SMBus contention or adapter transition). Switching to STANDBY for re-verification." -f $tickResult.Cur, $tickResult.Action, $MaxReadRetries, $curAc, $ec04Text) "WARN"
                $state = "Standby"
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

            $statusNowUtc = [DateTime]::UtcNow
            if (($statusNowUtc - $lastStatusLogUtc).TotalSeconds -ge $StatusIntervalSec) {
                $lastStatusLogUtc = $statusNowUtc
                $liveDesc = Format-ApproxWatts -WordVal $lastKnownIin
                Write-Log ("STATUS: State=Active, Profile={0}, IIN_HOST=0x{1:X4} ({2}), Target=0x{3:X4}, Poll={4}ms, Reapplies={5}, RecoveredGlitches={6}" -f $cfg.Profile, $lastKnownIin, $liveDesc, $cfg.TargetWord, $cfg.PollIntervalMs, $reapplyCount, $recoveredGlitchCount)
            }

            Start-Sleep -Milliseconds $cfg.PollIntervalMs
        } catch {
            $consecutiveErrors++
            if (($nowUtc - $lastErrorLogUtc).TotalSeconds -ge 10.0) {
                Write-Log ("Transient SMBus/EC error (#{0}): {1}" -f $consecutiveErrors, $_.Exception.Message) "WARN"
                $lastErrorLogUtc = $nowUtc
            }
            if ($consecutiveErrors -eq 5 -or $consecutiveErrors -eq 12) {
                Write-Log "Re-opening PawnIO handle after repeated SMBus errors..." "WARN"
                try { $bridge.OpenAndLoad($blobBytes) } catch { }
            }
            if ($consecutiveErrors -ge 20) {
                Write-Log "20 consecutive SMBus/EC errors reached; switching to STANDBY and re-verifying hardware." "ERROR"
                $state = "Standby"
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
