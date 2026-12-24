# install_actpfix_task.ps1
# Version: 0.3.1-fork (based on upstream v0.3.0)
# Installs actpfix_pawnio.ps1 into %ProgramData%\actpfix, verifies laptop variant compatibility,
# applies model-aware wattage guidance, hardens folder ACLs, and registers startup/logon/wake
# (including Modern Standby EventID 507) Scheduled Task.
# Works with Windows PowerShell 5.1 AND PowerShell 7+.
#
# Run in an elevated shell:
#   powershell.exe -ExecutionPolicy Bypass -File .\install_actpfix_task.ps1
# Optional:
#   -TargetValue 0x07          180W (recommended default) or 0x08 (230W on supported models with 230W+ brick)
#   -BootDelaySeconds 15       Delay applied ONLY to the Boot trigger (Wake/Logon triggers fire in 3-5s)
#   -Force                     Override laptop variant or model wattage cap
#   -Uninstall                 Remove task, legacy updater artifacts, and %ProgramData%\actpfix

param(
    [byte]$TargetValue = 0x07,
    [ValidateRange(0, 120)]
    [int]$BootDelaySeconds = 15,
    [switch]$Force,
    [switch]$Interactive,
    [switch]$DisableUpdateCheck,  # Deprecated compatibility no-op (auto-updater removed in fork)
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$ScriptVersion = "0.3.1-fork"
$taskName      = "ACTPFix (PawnIO)"
$installDir    = Join-Path $env:ProgramData "actpfix"

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-IsAdministrator)) {
    throw "Please run this script in an elevated PowerShell (Run as Administrator)."
}

function Remove-LegacyUpstreamUpdaterArtifacts {
    if (Get-ScheduledTask -TaskName "ACTPFix_UpdateCheck" -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName "ACTPFix_UpdateCheck" -Confirm:$false -ErrorAction SilentlyContinue
        Write-Output "Removed legacy upstream task 'ACTPFix_UpdateCheck'."
    }
    Remove-Item -Path "HKLM:\SOFTWARE\Classes\AppUserModelId\AcerNitroPowerFix.ACTPFix" -Recurse -Force -ErrorAction SilentlyContinue
    $cmdKey = "HKLM:\SOFTWARE\Classes\acernitrofix\shell\open\command"
    if (Test-Path $cmdKey) {
        $curCmd = (Get-ItemProperty -Path $cmdKey -Name "(Default)" -ErrorAction SilentlyContinue).'(Default)'
        if ($curCmd -like "*actpfix*") {
            Remove-Item -Path "HKLM:\SOFTWARE\Classes\acernitrofix" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($legacyFile in @("actpfix_updater.ps1", "update_state.json", "updater.log")) {
        $fp = Join-Path $installDir $legacyFile
        if (Test-Path $fp) { Remove-Item -Path $fp -Force -ErrorAction SilentlyContinue }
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

if ($Uninstall) {
    Write-Output "=== Uninstalling ACTPFix ==="
    foreach ($existingName in @($taskName, "AcerNitro_ACTP_180W_Fix")) {
        if (Get-ScheduledTask -TaskName $existingName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $existingName -Confirm:$false
        }
    }
    Remove-LegacyUpstreamUpdaterArtifacts
    if ((Get-Location).Path -like "$installDir*") { Set-Location "$env:SystemDrive\" }
    if (Test-Path $installDir) { Remove-Item -Path $installDir -Recurse -Force -ErrorAction SilentlyContinue }
    try { if (Get-Command Remove-EventLog -ErrorAction SilentlyContinue) { Remove-EventLog -Source "ACTPFix" -ErrorAction SilentlyContinue } } catch { }
    Write-Output "ACTPFix completely uninstalled."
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
        "ANV15-41"  = @{ Chassis = "15-inch Compact (AMD Rembrandt, Quanta ZYT)";  GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch board (65-75W GPU): 0x07 (180W) ONLY. 0x08 (230W) is blocked without -Force." }
        "ANV15-42"  = @{ Chassis = "15-inch Compact (AMD Phoenix, Quanta ZYTA)";   GpuTgp = "75W";    StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch board (75W GPU): 0x07 (180W) ONLY. 0x08 (230W) is blocked without -Force." }
        "ANV15-A31" = @{ Chassis = "15-inch Compact (AMD Rembrandt, Quanta ZKB)";  GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch board (65-75W GPU): 0x07 (180W) ONLY. 0x08 (230W) is blocked without -Force." }
        "ANV15-51"  = @{ Chassis = "15-inch Compact (Intel ADL/RPL, Quanta ZYPf)"; GpuTgp = "75W";    StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch board (75W GPU): 0x07 (180W) ONLY. 0x08 (230W) is blocked without -Force." }
        "ANV15-52"  = @{ Chassis = "15-inch Compact (Intel RPL, Quanta ZYQf)";     GpuTgp = "65-75W"; StockBrick = "135W"; Allow230W = $false; Note = "Compact 15-inch board (65-75W GPU): 0x07 (180W) ONLY. 0x08 (230W) is blocked without -Force." }
        "ANV16S-41" = @{ Chassis = "16-inch SLIM (AMD Zen4/5, Quanta ZPQf)";       GpuTgp = "85W";    StockBrick = "135W"; Allow230W = $false; Note = "SLIM 16-inch chassis (85W GPU): 0x07 (180W) strongly recommended; 0x08 (230W) blocked without -Force." }
        "ANV16S-61" = @{ Chassis = "16-inch SLIM (AMD Zen4/5, Quanta ZPQf)";       GpuTgp = "85W";    StockBrick = "135W"; Allow230W = $false; Note = "SLIM 16-inch chassis (85W GPU): 0x07 (180W) strongly recommended; 0x08 (230W) blocked without -Force." }
        "ANV16-72"  = @{ Chassis = "16-inch Standard (Intel Core H, Quanta ZPI)";  GpuTgp = "75-85W"; StockBrick = "135W"; Allow230W = $true;  Note = "0x07 (180W) recommended. 0x08 (230W) optional ONLY with 230W+ brick and active cooling." }
        "ANV17-I31" = @{ Chassis = "17-inch Standard (Intel, Quanta ITE51300-SB)"; GpuTgp = "75-95W"; StockBrick = "135W"; Allow230W = $false; Note = "Untested live: run -ReadOnly first, then 0x07 (180W); 0x08 requires -Force." }
    }
    if ($Variant -and $table.ContainsKey($Variant)) { return $table[$Variant] }
    return @{ Chassis = "Unlisted Quanta Model"; GpuTgp = "Unknown"; StockBrick = "135W"; Allow230W = $false; Note = "Use 0x07 (180W); 0x08 (230W) requires -Force." }
}

Write-Output ("ACTPFix Installer v" + $ScriptVersion)

# Variant pre-check before installing
$vInfo = Get-AcerNitroVariantInfo
Write-Output ("Detected system: Model='{0}', BaseBoard='{1}', BIOS='{2}', Variant='{3}'" -f $vInfo.Model, $vInfo.BaseBoard, $vInfo.BiosVer, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }))
$supported  = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
$useSmbus   = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
$useHook    = @("ANV16-41")
$factory180 = @("ANV16-A31")

if ($vInfo.Variant -notin $supported) {
    $msg = if ($vInfo.Variant -in $useSmbus) {
        "Detected $($vInfo.Variant) (Compal SMBus lock). Do NOT install ACTPFix - use SmbusIinFix instead!"
    } elseif ($vInfo.Variant -in $useHook) {
        "Detected $($vInfo.Variant) (Compal ProjectHookDxe). Do NOT install ACTPFix - use ProjectHookFix instead!"
    } elseif ($vInfo.Variant -in $factory180) {
        "Detected $($vInfo.Variant) which ships with factory 180W (ACTP=0x07) - no fix needed."
    } else {
        "System variant '$($vInfo.Variant)' (Model='$($vInfo.Model)') is not in the verified ACTPFix list ($($supported -join ', '))."
    }
    if (-not $Force) {
        throw ("VARIANT SAFETY ABORT: " + $msg + " Pass -Force to override.")
    }
    Write-Warning ("Variant check overridden with -Force: " + $msg)
}

$guidance = Get-ActpModelGuidance -Variant $vInfo.Variant
Write-Output ""
Write-Output ("Platform     : {0}" -f $guidance.Chassis)
Write-Output ("GPU TGP      : {0} | Stock Brick: {1}" -f $guidance.GpuTgp, $guidance.StockBrick)
Write-Output ("Guidance     : {0}" -f $guidance.Note)
Write-Output ""

$IsInteractiveShell = [Environment]::UserInteractive -and (@([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' }).Count -eq 0)
if (($Interactive -or (-not $PSBoundParameters.ContainsKey("TargetValue"))) -and $IsInteractiveShell) {
    Write-Output "Select Quanta ACTP target profile (EC RAM 0x6D):"
    Write-Output "  [1] 180W (0x07) [RECOMMENDED] - Min 180W barrel brick (safe for 180W & 230W bricks)"
    if ($guidance.Allow230W) {
        Write-Output "  [2] 230W (0x08) [230W+ BRICK ONLY] - Higher thermal/VRM load; never game while charging battery"
    } else {
        Write-Output "  [2] 230W (0x08) [NOT RECOMMENDED FOR THIS MODEL - blocked without -Force]"
    }
    while ($true) {
        $ans = Read-Host "Choose profile [1-2] (Enter = 1 [180W / 0x07])"
        if ([string]::IsNullOrWhiteSpace($ans) -or $ans.Trim() -eq "1" -or $ans.Trim() -match '^(180w|0x07)$') {
            $TargetValue = 0x07; break
        }
        if ($ans.Trim() -eq "2" -or $ans.Trim() -match '^(230w|0x08)$') {
            $TargetValue = 0x08; break
        }
        Write-Output "Invalid selection. Enter 1 (180W) or 2 (230W)."
    }
}

if (($TargetValue -notin @(0x07, 0x08)) -and (-not $Force)) {
    throw ("Safety abort: TargetValue 0x{0:X2} is not allowed (use 0x07 = 180W or 0x08 = 230W; never use 0x06 = 100W)." -f $TargetValue)
}
if (($TargetValue -eq 0x08) -and (-not $guidance.Allow230W) -and (-not $Force)) {
    throw ("MODEL SAFETY ABORT: 0x08 (230W) is blocked for $($vInfo.Variant) ($($guidance.Chassis)). $($guidance.Note)")
}

New-Item -ItemType Directory -Path $installDir -Force | Out-Null
Remove-LegacyUpstreamUpdaterArtifacts

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

$sourceScript = Join-Path $baseDir "actpfix_pawnio.ps1"
if (-not (Test-Path $sourceScript)) { $sourceScript = Join-Path (Get-Location).Path "actpfix_pawnio.ps1" }
if (-not (Test-Path $sourceScript)) {
    throw "actpfix_pawnio.ps1 not found next to installer or in current folder"
}
$script = Join-Path $installDir "actpfix_pawnio.ps1"
if ($sourceScript -ne $script) { Copy-Item -Path $sourceScript -Destination $script -Force }

$sourceInstaller = Join-Path $baseDir "install_actpfix_task.ps1"
if ((Test-Path $sourceInstaller) -and ($sourceInstaller -ne (Join-Path $installDir "install_actpfix_task.ps1"))) {
    Copy-Item -Path $sourceInstaller -Destination (Join-Path $installDir "install_actpfix_task.ps1") -Force
}

$sourceBlob = Join-Path $baseDir "LpcACPIEC.bin"
if (-not (Test-Path $sourceBlob)) { $sourceBlob = Join-Path (Get-Location).Path "LpcACPIEC.bin" }
if ((Test-Path $sourceBlob) -and ($sourceBlob -ne (Join-Path $installDir "LpcACPIEC.bin"))) {
    Copy-Item -Path $sourceBlob -Destination (Join-Path $installDir "LpcACPIEC.bin") -Force
} elseif (-not (Test-Path (Join-Path $installDir "LpcACPIEC.bin"))) {
    Write-Output "NOTE: LpcACPIEC.bin not found locally - script will download latest release on first run."
}

$targetHex = "0x" + ("{0:X2}" -f $TargetValue)
$cfgObj = [ordered]@{
    Version          = $ScriptVersion
    TargetValue      = $targetHex
    BootDelaySeconds = $BootDelaySeconds
    Force            = [bool]$Force
}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $installDir "config.json"), ($cfgObj | ConvertTo-Json -Depth 3), $utf8NoBom)
Protect-InstallDirectoryAcl -Path $installDir

$psExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
if (-not (Test-Path $psExe)) {
    $cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($cmd) { $psExe = $cmd.Source }
}
if (-not (Test-Path $psExe)) {
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($cmd) { $psExe = $cmd.Source }
}
if (-not (Test-Path $psExe)) { throw "No PowerShell executable found" }

try {
    if (Get-Command New-EventLog -ErrorAction SilentlyContinue) {
        New-EventLog -LogName Application -Source "ACTPFix" -ErrorAction Stop | Out-Null
    }
} catch { }

foreach ($existingName in @($taskName, "AcerNitro_ACTP_180W_Fix")) {
    if (Get-ScheduledTask -TaskName $existingName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $existingName -Confirm:$false
    }
}

# Boot delay is applied ONLY on BootTrigger; Logon/Wake triggers run promptly (3-5s)
$arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -DelaySeconds 0 -TargetValue $targetHex"
if ($Force) { $arguments += " -Force" }

$xmlSafePs     = [System.Security.SecurityElement]::Escape($psExe)
$xmlSafeArgs   = [System.Security.SecurityElement]::Escape($arguments)
$xmlSafeDir    = [System.Security.SecurityElement]::Escape($installDir)
$bootDelayIso  = "PT" + $BootDelaySeconds + "S"

$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>ACTPFix - Raises Quanta EC RAM 0x6D (ACTP) power limit via PawnIO on supported Acer Nitro models.</Description>
    <Author>ACTPFix</Author>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>$bootDelayIso</Delay>
    </BootTrigger>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <Delay>PT5S</Delay>
    </LogonTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT3S</Delay>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT3S</Delay>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and (EventID=107 or EventID=507)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <UseUnifiedSchedulingEngine>true</UseUnifiedSchedulingEngine>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$xmlSafePs</Command>
      <Arguments>$xmlSafeArgs</Arguments>
      <WorkingDirectory>$xmlSafeDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

Register-ScheduledTask -TaskName $taskName -Xml $taskXml -Force | Out-Null

Write-Output ""
Write-Output ("Registered: '" + $taskName + "' (TargetValue=" + $targetHex + ")")
Write-Output ("  - At startup          (SYSTEM, delay " + $BootDelaySeconds + "s)")
Write-Output "  - At logon            (SYSTEM, delay 5s)"
Write-Output "  - On Sleep/Hibernate/Modern Standby Wake (SYSTEM, delay 3s - IDs 1, 107, 507)"
Write-Output ("  - WorkingDirectory: " + $installDir)
Write-Output ""
Write-Output ("Verify : Get-ScheduledTask -TaskName '" + $taskName + "' | Get-ScheduledTaskInfo")
Write-Output ("Run now: Start-ScheduledTask -TaskName '" + $taskName + "'")
Write-Output ("Log    : " + (Join-Path $installDir "actpfix.log"))
Write-Output ("Upstream check: powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`" -CheckUpstream")
Write-Output ("Remove : powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $installDir 'install_actpfix_task.ps1')`" -Uninstall")
