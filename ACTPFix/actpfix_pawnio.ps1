# actpfix_pawnio.ps1 - Quanta EC RAM 0x6D (ACTP / 0x056D / 0xFE70856D) <- 0x07 (180W)
# Version: 0.4.6-fork (based on upstream v0.3.0)
# Compatible with Windows PowerShell 5.1 AND PowerShell 7+.
# Run in an elevated shell:
#   powershell.exe -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1
#   pwsh           -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1
# Optional flags:
#   -ReadOnly          Only read and display EC RAM 0x6D without modifying it
#   -TargetValue 0x08  Write 230W code on supported models with a 230W+ brick (default: 0x07 = 180W; never write 0x06!)
#   -DelaySeconds 0    Startup delay in seconds
#   -CheckUpstream     Read-only check if upstream Faxcon/acer-nitro-power-limit-unlock published a newer release
#   -Force             Override laptop variant check, model wattage cap, and/or unexpected initial EC value
#
# Requires: Official signed PawnIO installed (https://pawnio.eu).
# Uses official signed LpcACPIEC.bin (ports 0x62/0x66) from namazso/PawnIO.Modules.

param(
    [int]$DelaySeconds = 0,
    [byte]$TargetValue = 0x07,
    [switch]$ReadOnly,
    [switch]$CheckUpstream,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ScriptVersion         = "0.4.6-fork"
$UpstreamBaseVersion   = "0.3.0"
$UpstreamRepo          = "Faxcon/acer-nitro-power-limit-unlock"

$dir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$blob    = Join-Path $dir "LpcACPIEC.bin"
$logFile = Join-Path $dir "actpfix.log"

function Write-Log([string]$m) {
    $line = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") + "  " + $m
    try {
        if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 524288)) {
            $oldLog = Join-Path $dir "actpfix.old.log"
            Move-Item -Path $logFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
        }
        Add-Content -Path $logFile -Value $line -ErrorAction SilentlyContinue
    } catch { }
}

function Invoke-UpstreamReleaseCheck {
    Write-Output ("=== Upstream Release Check (Read-Only | Fork v{0} based on upstream v{1}) ===" -f $ScriptVersion, $UpstreamBaseVersion)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tag = $null; $htmlUrl = $null
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$UpstreamRepo/releases/latest" `
            -Headers @{ "User-Agent" = "ACTPFix-Fork/$ScriptVersion"; "Accept" = "application/vnd.github+json" } `
            -UseBasicParsing -TimeoutSec 10
        if ($rel -and $rel.tag_name) {
            $tag = [string]$rel.tag_name
            $htmlUrl = if ($rel.html_url) { [string]$rel.html_url } else { "https://github.com/$UpstreamRepo/releases/tag/$tag" }
        }
    } catch {
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://github.com/$UpstreamRepo/releases/latest")
            $req.Method = "HEAD"; $req.AllowAutoRedirect = $true; $req.Timeout = 10000
            $req.UserAgent = "ACTPFix-Fork/$ScriptVersion"
            $resp = $req.GetResponse()
            try { $finalUri = $resp.ResponseUri.AbsoluteUri } finally { $resp.Close() }
            if ($finalUri -match '/releases/tag/([^/?#]+)') { $tag = $Matches[1]; $htmlUrl = $finalUri }
        } catch { }
    }
    if (-not $tag) { Write-Output "Unable to reach GitHub ($UpstreamRepo) - offline or rate-limited."; return }
    $cleanTag = ($tag.Trim() -replace '^[vV]', '')
    $upVer = $null
    if ($cleanTag -match '^(\d+\.\d+\.\d+)') { $upVer = [version]$Matches[1] }
    elseif ($cleanTag -match '^(\d+\.\d+)') { $upVer = [version]($Matches[1] + ".0") }
    if ($upVer -and ($upVer -gt [version]$UpstreamBaseVersion)) {
        Write-Output ("[UPSTREAM RELEASE AVAILABLE] Upstream {0} published {1} (fork base: v{2})." -f $UpstreamRepo, $tag, $UpstreamBaseVersion)
        Write-Output ("Release page : {0}" -f $htmlUrl)
        Write-Output "NOTE: Auto-update is disabled in this fork so local modifications are never overwritten."
    } else {
        Write-Output ("Upstream {0} latest release is {1} (matches fork base v{2})." -f $UpstreamRepo, $tag, $UpstreamBaseVersion)
    }
}

if ($CheckUpstream) {
    Invoke-UpstreamReleaseCheck
    exit 0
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

function Get-ActpModelGuidance {
    param([string]$Variant)
    $table = @{
        "ANV15-41"  = @{ Chassis = "15-inch Compact (AMD Rembrandt, Quanta ZYT)";    GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch 135W board (65-75W GPU): use 0x07 (180W) only; 0x08 (230W) is excessive and blocked without -Force." }
        "ANV15-42"  = @{ Chassis = "15-inch Compact (AMD Phoenix, Quanta ZYTA)";     GpuTgp = "75W";    StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch 135W board (75W GPU): use 0x07 (180W) only; 0x08 (230W) blocked without -Force." }
        "ANV15-A31" = @{ Chassis = "15-inch Compact (AMD Rembrandt, Quanta ZKB)";    GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch 135W board (65-75W GPU): use 0x07 (180W) only; 0x08 (230W) blocked without -Force." }
        "ANV15-51"  = @{ Chassis = "15-inch Compact (Intel ADL/RPL, Quanta ZYPf)";   GpuTgp = "75W";    StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch 135W board (75W GPU): use 0x07 (180W) only; 0x08 (230W) blocked without -Force." }
        "ANV15-52"  = @{ Chassis = "15-inch Compact (Intel RPL, Quanta ZYQf)";       GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch 135W board (65-75W GPU): use 0x07 (180W) only; 0x08 (230W) blocked without -Force." }
        "ANV16S-41" = @{ Chassis = "16-inch SLIM (AMD Zen4/5, Quanta ZPQf)";         GpuTgp = "85W";    StockBrick = "135W"; Allow230W = $false; Note = "SLIM 16-inch chassis (85W GPU): 0x07 (180W) strongly recommended; 0x08 (230W) blocked without -Force." }
        "ANV16S-61" = @{ Chassis = "16-inch SLIM (AMD Zen4/5, Quanta ZPQf)";         GpuTgp = "85W";    StockBrick = "135W"; Allow230W = $false; Note = "SLIM 16-inch chassis (85W GPU): 0x07 (180W) strongly recommended; 0x08 (230W) blocked without -Force." }
        "ANV16-72"  = @{ Chassis = "16-inch Standard (Intel Core H, Quanta ZPI)";    GpuTgp = "75-85W"; StockBrick = "135W"; Allow230W = $true;  Note = "0x07 (180W) recommended for 180W/230W bricks. 0x08 (230W) optional ONLY with 230W+ brick and active cooling." }
        "ANV17-I31" = @{ Chassis = "17-inch Standard (Intel, Quanta ITE51300-SB)";   GpuTgp = "75-95W"; StockBrick = "135W"; Allow230W = $false; Note = "Not yet live-tested: run -ReadOnly first, then 0x07 (180W); 0x08 requires -Force." }
    }
    if ($Variant -and $table.ContainsKey($Variant)) { return $table[$Variant] }
    return @{ Chassis = "Unlisted Quanta Model"; GpuTgp = "Unknown"; StockBrick = "135W"; Allow230W = $false; Note = "Use 0x07 (180W) safely; 0x08 (230W) requires -Force." }
}

function Assert-ActpFixVariantCompatibility {
    param([switch]$AllowOverride, [switch]$IsReadOnly)
    $info = Get-AcerNitroVariantInfo
    $summary = "Model='$($info.Model)', BaseBoard='$($info.BaseBoard)', BIOS='$($info.BiosVer)', DetectedVariant='$(if ($info.Variant) { $info.Variant } else { 'UNKNOWN' })'"
    Write-Host ("System: " + $summary)
    Write-Log ("System: " + $summary)

    $supported  = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
    $useSmbus   = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
    $useHook    = @("ANV16-41")
    $factory180 = @("ANV16-A31")

    if ($info.Variant -in $supported) {
        if ($info.Variant -eq "ANV17-I31" -and (-not $IsReadOnly)) {
            Write-Host "NOTE: ANV17-I31 (ITE51300-SB) is statically matched; run -ReadOnly first to confirm EC[0x6D] = 0x02."
            Write-Log "NOTE: ANV17-I31 detected (static match)."
        }
        return $info
    }
    if ($IsReadOnly) {
        Write-Host "NOTE: Running in -ReadOnly mode on unlisted/other variant ($($info.Variant))."
        return $info
    }

    $reason = ""
    if ($info.Variant -in $useSmbus) {
        $reason = "Detected $($info.Variant) (Compal EC with SMBus lock). ACTPFix is for Quanta models - use SmbusIinFix instead!"
    } elseif ($info.Variant -in $useHook) {
        $reason = "Detected $($info.Variant) (Compal ProjectHookDxe). ACTPFix is for Quanta models - use ProjectHookFix instead!"
    } elseif ($info.Variant -in $factory180) {
        $reason = "Detected $($info.Variant) which ships with factory 180W (ACTP=0x07) - no fix is needed."
    } else {
        $reason = "Laptop variant '$($info.Variant)' (Model='$($info.Model)') is not in the verified ACTPFix compatibility list ($($supported -join ', '))."
    }

    if ($AllowOverride) {
        Write-Warning ("Variant check overridden with -Force: " + $reason)
        Write-Log ("WARN (Force override): " + $reason)
        return $info
    } else {
        throw ("VARIANT SAFETY ABORT: " + $reason + " Pass -Force only if you have verified Quanta ACTP 0x6D compatibility.")
    }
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

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if ((-not $PSBoundParameters.ContainsKey("DelaySeconds")) -and $env:ACTPFIX_DELAY) {
    $DelaySeconds = [int]$env:ACTPFIX_DELAY
}

Write-Output ("ACTPFix v" + $ScriptVersion)
Write-Log ("START v" + $ScriptVersion + ": user=" + $env:USERNAME + ", ps=" + $PSVersionTable.PSVersion + ", delay=" + $DelaySeconds + "s, target=0x" + ("{0:X2}" -f $TargetValue) + ", readOnly=" + $ReadOnly)

$handle = [IntPtr]::Zero
$mutex  = $null
$owned  = $false

try {
    if (-not (Test-IsAdministrator)) {
        throw "Administrator / SYSTEM privileges are required to access PawnIO EC ports. Run PowerShell as Administrator."
    }

    # Strict allowlist: only 0x07 (180W) or 0x08 (230W) unless -Force (0x06 maps to 100W / 0x0280!)
    if ((-not $ReadOnly) -and ($TargetValue -notin @(0x07, 0x08)) -and (-not $Force)) {
        throw ("Safety abort: TargetValue 0x{0:X2} is not in the safe Quanta ACTP allowlist (0x07 = 180W, 0x08 = 230W; never use 0x06 = 100W). Pass -Force only if intentional." -f $TargetValue)
    }

    $vInfo    = Assert-ActpFixVariantCompatibility -AllowOverride:$Force -IsReadOnly:$ReadOnly
    $guidance = Get-ActpModelGuidance -Variant $vInfo.Variant

    if (-not $ReadOnly) {
        if (($TargetValue -eq 0x08) -and (-not $guidance.Allow230W) -and (-not $Force)) {
            throw ("MODEL SAFETY ABORT: TargetValue 0x08 (230W) is NOT recommended for {0} ({1}). {2}" -f $vInfo.Variant, $guidance.Chassis, $guidance.Note)
        }
        if ($TargetValue -eq 0x08) {
            Write-Output ("SAFETY NOTICE (230W / 0x08): {0}" -f $guidance.Note)
        }
    }

    if ($DelaySeconds -gt 0) { Start-Sleep -Seconds $DelaySeconds }

    Add-Type -AssemblyName System.IO.Compression.FileSystem

    # 1. Detect manually placed LpcACPIEC.bin in subfolder if not next to script
    if (-not (Test-Path $blob)) {
        $subBin = Get-ChildItem -Path $dir -Filter "LpcACPIEC.bin" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($subBin) {
            Copy-Item -Path $subBin.FullName -Destination $blob -Force
            Write-Log ("Found local LpcACPIEC.bin at: " + $subBin.FullName)
        }
    }

    # 2. Extract LpcACPIEC.bin if user placed a PawnIO.Modules release .zip in this folder
    if (-not (Test-Path $blob)) {
        $localZips = Get-ChildItem -Path $dir -Filter "*.zip" -File -ErrorAction SilentlyContinue
        foreach ($zf in $localZips) {
            try {
                $zip = [System.IO.Compression.ZipFile]::OpenRead($zf.FullName)
                try {
                    $entry = $zip.Entries | Where-Object { $_.Name -eq "LpcACPIEC.bin" } | Select-Object -First 1
                    if ($entry) {
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $blob, $true)
                        Write-Log ("Extracted LpcACPIEC.bin from local archive: " + $zf.Name)
                        break
                    }
                } finally {
                    $zip.Dispose()
                }
            } catch { }
        }
    }

    # 3. Auto-download latest official signed release if still missing
    if (-not (Test-Path $blob)) {
        Write-Output "Downloading latest official signed LpcACPIEC.bin module..."
        Write-Log "Downloading latest official signed LpcACPIEC.bin module..."
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $downloadUrl = $null
            $isDirectBin = $false

            try {
                $release = Invoke-RestMethod -Uri "https://api.github.com/repos/namazso/PawnIO.Modules/releases/latest" `
                    -Headers @{ "User-Agent" = "ACTPFix-PowerShell" } -UseBasicParsing -TimeoutSec 15
                $binAsset = $release.assets | Where-Object { $_.name -eq "LpcACPIEC.bin" } | Select-Object -First 1
                if ($binAsset -and $binAsset.browser_download_url) {
                    $downloadUrl = $binAsset.browser_download_url
                    $isDirectBin = $true
                } else {
                    $zipAsset = $release.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1
                    if ($zipAsset -and $zipAsset.browser_download_url) {
                        $downloadUrl = $zipAsset.browser_download_url
                    }
                }
            } catch {
                Write-Log ("GitHub API lookup failed, using fallback release URL: " + $_.Exception.Message)
            }

            if (-not $downloadUrl) {
                $downloadUrl = "https://github.com/namazso/PawnIO.Modules/releases/download/0.2.12/release_0_2_12.zip"
            }

            if ($isDirectBin) {
                Invoke-WebRequest -Uri $downloadUrl -OutFile $blob -UseBasicParsing -TimeoutSec 30
            } else {
                $tmpZip = Join-Path $env:TEMP ("pawnio_modules_" + [Guid]::NewGuid().ToString("N") + ".zip")
                try {
                    Invoke-WebRequest -Uri $downloadUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
                    $zip = [System.IO.Compression.ZipFile]::OpenRead($tmpZip)
                    try {
                        $entry = $zip.Entries | Where-Object { $_.Name -eq "LpcACPIEC.bin" } | Select-Object -First 1
                        if (-not $entry) { throw "LpcACPIEC.bin not found in release zip ($downloadUrl)" }
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $blob, $true)
                    } finally {
                        $zip.Dispose()
                    }
                } finally {
                    Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {
            throw ("Could not download official module (" + $_.Exception.Message + "). You can manually place LpcACPIEC.bin into: " + $dir)
        }
    }

    $bytes = [System.IO.File]::ReadAllBytes($blob)
    if ($bytes.Length -lt 64) {
        throw "LpcACPIEC.bin is too small/corrupt ($($bytes.Length) bytes)."
    }
    if ($bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B) {
        throw "LpcACPIEC.bin appears to be a .zip file (PK header), not the extracted .bin file."
    }

    # --- Locate PawnIOLib.dll (prefer official system installation before local folder) ---
    $libPath = $null
    $reg = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO" `
            -Name InstallLocation -ErrorAction SilentlyContinue
    if ($reg -and $reg.InstallLocation -and (Test-Path (Join-Path $reg.InstallLocation "PawnIOLib.dll"))) {
        $libPath = Join-Path $reg.InstallLocation "PawnIOLib.dll"
    }
    if (-not $libPath) {
        $pf86 = ${env:ProgramFiles(x86)}
        foreach ($c in @(
            (Join-Path $env:ProgramFiles "PawnIO\PawnIOLib.dll"),
            (Join-Path $pf86 "PawnIO\PawnIOLib.dll"),
            "C:\Program Files\PawnIO\PawnIOLib.dll",
            (Join-Path $dir "PawnIOLib.dll")
        )) {
            if ($c -and (Test-Path $c)) { $libPath = $c; break }
        }
    }
    if (-not $libPath) {
        foreach ($p in ($env:PATH -split ';')) {
            if (-not $p) { continue }
            $c = Join-Path $p "PawnIOLib.dll"
            if (Test-Path $c) { $libPath = $c; break }
        }
    }
    if (-not $libPath) {
        throw "PawnIOLib.dll not found. Install PawnIO (https://pawnio.eu)."
    }
    Write-Output ("Using PawnIOLib: " + $libPath)
    Write-Log ("Using PawnIOLib: " + $libPath)

    if (-not ("ActpEcBridgeV3" -as [type])) {
        $cs = @"
using System;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class ActpEcBridgeV3 {
    [DllImport(@"$libPath", EntryPoint="pawnio_open_win32", CallingConvention=CallingConvention.StdCall)]
    public static extern int Open(out IntPtr handle);
    [DllImport(@"$libPath", EntryPoint="pawnio_load_win32", CallingConvention=CallingConvention.StdCall)]
    public static extern int Load(IntPtr handle, byte[] blob, UIntPtr size);
    [DllImport(@"$libPath", EntryPoint="pawnio_execute_win32", CallingConvention=CallingConvention.StdCall, CharSet=CharSet.Ansi)]
    public static extern int Execute(IntPtr handle, string name,
        ulong[] inBuf, UIntPtr inSize, ulong[] outBuf, UIntPtr outSize, out UIntPtr retSize);
    [DllImport(@"$libPath", EntryPoint="pawnio_close_win32", CallingConvention=CallingConvention.StdCall)]
    public static extern int Close(IntPtr handle);

    private const byte EcBusyMask = 0x33;

    private readonly IntPtr _h;
    private readonly ulong[] _in1 = new ulong[1];
    private readonly ulong[] _in2 = new ulong[2];
    private readonly ulong[] _out1 = new ulong[1];
    private readonly UIntPtr _sz1 = new UIntPtr(1);
    private readonly UIntPtr _sz2 = new UIntPtr(2);

    public byte LastStatus { get; private set; }
    public byte InitStatus { get; private set; }

    public ActpEcBridgeV3(IntPtr handle) { _h = handle; }

    public byte ReadPort(ushort port) {
        _in1[0] = port;
        UIntPtr ret;
        int hr = Execute(_h, "ioctl_pio_read", _in1, _sz1, _out1, _sz1, out ret);
        if (hr < 0) throw new Exception(string.Format(CultureInfo.InvariantCulture, "ioctl_pio_read(0x{0:X2}) failed: 0x{1:X8}", port, hr));
        return (byte)_out1[0];
    }

    public void WritePort(ushort port, byte val) {
        _in2[0] = port;
        _in2[1] = val;
        UIntPtr ret;
        int hr = Execute(_h, "ioctl_pio_write", _in2, _sz2, _out1, UIntPtr.Zero, out ret);
        if (hr < 0) throw new Exception(string.Format(CultureInfo.InvariantCulture, "ioctl_pio_write(0x{0:X2},0x{1:X2}) failed: 0x{2:X8}", port, val, hr));
    }

    public bool WaitIbfClear(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            if (i > 0) Thread.SpinWait(64);
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x02) == 0) return true;
        }
        return false;
    }

    public bool WaitObfSet(int maxPolls) {
        for (int i = 0; i < maxPolls; i++) {
            if (i > 0) Thread.SpinWait(64);
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & 0x01) != 0) return true;
        }
        return false;
    }

    private bool WaitEcPortQuiet(int maxWaitMs) {
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < maxWaitMs) {
            byte s = ReadPort(0x66);
            LastStatus = s;
            if ((s & EcBusyMask) == 0) {
                Thread.SpinWait(128);
                byte s2 = ReadPort(0x66);
                LastStatus = s2;
                if ((s2 & EcBusyMask) == 0) return true;
            }
            Thread.Sleep(2);
        }
        return false;
    }

    private bool BeginBurst() {
        byte pre = ReadPort(0x66);
        LastStatus = pre;
        if ((pre & EcBusyMask) != 0) return false;
        WritePort(0x66, 0x82);
        if (WaitObfSet(120)) ReadPort(0x62);
        return true;
    }

    private void ExitBurstSafe() {
        try {
            if (WaitIbfClear(400)) {
                WritePort(0x66, 0x83);
                WaitIbfClear(400);
            }
        } catch { }
    }

    public int ReadEcRam(byte addr) {
        InitStatus = ReadPort(0x66);
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 12; attempt++) {
                if (!WaitEcPortQuiet(100)) { Thread.Sleep(15); continue; }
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
                Thread.Sleep(5);
            }
            return -1;
        } finally {
            Thread.CurrentThread.Priority = prev;
        }
    }

    public void WriteEcRam(byte addr, byte val) {
        ThreadPriority prev = Thread.CurrentThread.Priority;
        try {
            for (int attempt = 1; attempt <= 8; attempt++) {
                if (!WaitEcPortQuiet(100)) { Thread.Sleep(15); continue; }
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
                Thread.Sleep(5);
            }
            throw new Exception(string.Format(CultureInfo.InvariantCulture, "WriteEcRam(0x{0:X2},0x{1:X2}) failed after 8 attempts (lastStatus=0x{2:X2})", addr, val, LastStatus));
        } finally {
            Thread.CurrentThread.Priority = prev;
        }
    }
}
"@
        Add-Type -TypeDefinition $cs
    }

    $mutex = New-SharedMutex -Name "Global\Access_EC"
    try {
        $owned = $mutex.WaitOne(5000)
    } catch [System.Threading.AbandonedMutexException] {
        $owned = $true
    }
    if (-not $owned) { throw "Could not acquire Access_EC mutex (RWEverything open?)" }

    $hr = -1
    for ($i = 1; $i -le 10; $i++) {
        $hr = [ActpEcBridgeV3]::Open([ref]$handle)
        if ($hr -ge 0) {
            Write-Log ("pawnio_open OK on attempt " + $i)
            break
        }
        Write-Log ("pawnio_open attempt " + $i + " failed: 0x" + ("{0:X8}" -f $hr))
        Start-Sleep -Seconds 3
    }
    if ($hr -lt 0) {
        throw ("pawnio_open failed after 10 attempts: 0x" + ("{0:X8}" -f $hr))
    }

    $blobLen = New-Object System.UIntPtr([uint64]$bytes.Length)
    $hr = [ActpEcBridgeV3]::Load($handle, $bytes, $blobLen)
    if ($hr -lt 0) { throw ("pawnio_load failed: 0x" + ("{0:X8}" -f $hr)) }

    $ec = New-Object ActpEcBridgeV3($handle)

    # Quanta ACTP lives at EC XDATA 0x056D == ACPI EC offset 0x6D (0xFE70856D)
    [byte]$ecOffset = 0x6D
    $before = $ec.ReadEcRam($ecOffset)
    if ($before -lt 0) {
        throw ("Timeout reading EC RAM 0x6D on port 0x66/0x62 (initStatus=0x" + ("{0:X2}" -f $ec.InitStatus) + ", lastStatus=0x" + ("{0:X2}" -f $ec.LastStatus) + ")")
    }
    Write-Output ("Before: EC RAM 0x6D (ACTP) = 0x" + ("{0:X2}" -f $before))
    Write-Log    ("Before: EC RAM 0x6D (ACTP) = 0x" + ("{0:X2}" -f $before))

    if ($ReadOnly) {
        $msg = "READ-ONLY: EC RAM 0x6D (ACTP) = 0x" + ("{0:X2}" -f $before)
        Write-Output $msg
        Write-Log $msg
    } else {
        if (-not $Force -and $before -ne 0x02 -and $before -ne $TargetValue) {
            throw ("Safety abort: expected ACTP=0x02 (or 0x" + ("{0:X2}" -f $TargetValue) + "), got 0x" + ("{0:X2}" -f $before) + ". Use -Force to override.")
        }

        if ($before -eq $TargetValue) {
            $msg = "ACTP already 0x" + ("{0:X2}" -f $before) + " (no change needed)"
            Write-Output $msg
            Write-Log ("OK: " + $msg)
        } else {
            $after = -1
            for ($w = 1; $w -le 3; $w++) {
                $ec.WriteEcRam($ecOffset, $TargetValue)
                Start-Sleep -Milliseconds 50
                $after = $ec.ReadEcRam($ecOffset)
                if ($after -eq $TargetValue) { break }
                Write-Log ("Write/verify attempt " + $w + " read back " + $after)
            }
            if ($after -lt 0) {
                throw ("Read-back timeout after write (initStatus=0x" + ("{0:X2}" -f $ec.InitStatus) + ", lastStatus=0x" + ("{0:X2}" -f $ec.LastStatus) + ")")
            }
            if ($after -ne $TargetValue) {
                throw ("Verify failed: wrote 0x" + ("{0:X2}" -f $TargetValue) + ", read back 0x" + ("{0:X2}" -f $after))
            }
            $msg = "SUCCESS: EC RAM 0x6D (ACTP) = 0x" + ("{0:X2}" -f $after)
            Write-Output $msg
            Write-Log ($msg + " (user=" + $env:USERNAME + ")")
        }
    }

    try {
        if (Get-Command Write-EventLog -ErrorAction SilentlyContinue) {
            Write-EventLog -LogName Application -Source "ACTPFix" -EventId 200 `
                -EntryType Information -Message $msg -ErrorAction Stop
        }
    } catch { }
}
catch {
    Write-Error $_
    Write-Log ("ERROR: " + $_.Exception.Message)
    try {
        if (Get-Command Write-EventLog -ErrorAction SilentlyContinue) {
            Write-EventLog -LogName Application -Source "ACTPFix" -EventId 100 `
                -EntryType Error -Message $_.Exception.Message -ErrorAction SilentlyContinue
        }
    } catch { }
    throw
}
finally {
    if ($handle -ne [IntPtr]::Zero) { [void][ActpEcBridgeV3]::Close($handle) }
    if ($null -ne $mutex) {
        if ($owned) { try { $mutex.ReleaseMutex() } catch { } }
        $mutex.Dispose()
    }
}
