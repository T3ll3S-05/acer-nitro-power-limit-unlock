# install_projecthookfix_task.ps1
# Version: 0.3.1-fork (based on upstream v0.3.0)
# Installs projecthookfix_pawnio.ps1 into %ProgramData%\projecthookfix,
# verifies laptop variant compatibility (Compal ANV16-41), lets user pick 180W (0x08) or 230W (0x0A),
# hardens folder ACLs, and registers startup/logon/wake (including Modern Standby EventID 507) Scheduled Task.
# Works with Windows PowerShell 5.1 AND PowerShell 7+.
#
# Run in an elevated shell:
#   powershell.exe -ExecutionPolicy Bypass -File .\install_projecthookfix_task.ps1
# Optional:
#   -TargetValue 0x08          180W profile (recommended for 180W bricks)
#   -TargetValue 0x0A          230W profile (original BIOS 1.04 value; requires 230W brick)
#   -BootDelaySeconds 15       Delay applied ONLY to the Boot trigger
#   -Force                     Override laptop variant compatibility check
#   -Uninstall                 Remove task, legacy updater artifacts, and %ProgramData%\projecthookfix

param(
    [byte]$TargetValue = 0x08,
    [ValidateRange(0, 120)]
    [int]$BootDelaySeconds = 15,
    [switch]$Force,
    [switch]$Interactive,
    [switch]$DisableUpdateCheck,  # Deprecated compatibility no-op (auto-updater removed in fork)
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$ScriptVersion = "0.3.1-fork"
$taskName      = "ProjectHookFix (PawnIO)"
$installDir    = Join-Path $env:ProgramData "projecthookfix"

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-IsAdministrator)) {
    throw "Please run this script in an elevated PowerShell (Run as Administrator)."
}

function Remove-LegacyUpstreamUpdaterArtifacts {
    if (Get-ScheduledTask -TaskName "ProjectHookFix_UpdateCheck" -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName "ProjectHookFix_UpdateCheck" -Confirm:$false -ErrorAction SilentlyContinue
        Write-Output "Removed legacy upstream task 'ProjectHookFix_UpdateCheck'."
    }
    Remove-Item -Path "HKLM:\SOFTWARE\Classes\AppUserModelId\AcerNitroPowerFix.ProjectHookFix" -Recurse -Force -ErrorAction SilentlyContinue
    $cmdKey = "HKLM:\SOFTWARE\Classes\acernitrofix\shell\open\command"
    if (Test-Path $cmdKey) {
        $curCmd = (Get-ItemProperty -Path $cmdKey -Name "(Default)" -ErrorAction SilentlyContinue).'(Default)'
        if ($curCmd -like "*projecthookfix*") {
            Remove-Item -Path "HKLM:\SOFTWARE\Classes\acernitrofix" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($legacyFile in @("projecthookfix_updater.ps1", "update_state.json", "updater.log")) {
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
    Write-Output "=== Uninstalling ProjectHookFix ==="
    foreach ($existingName in @($taskName, "EC Limit Fix (PawnIO)")) {
        if (Get-ScheduledTask -TaskName $existingName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $existingName -Confirm:$false
        }
    }
    Remove-LegacyUpstreamUpdaterArtifacts
    if ((Get-Location).Path -like "$installDir*") { Set-Location "$env:SystemDrive\" }
    if (Test-Path $installDir) { Remove-Item -Path $installDir -Recurse -Force -ErrorAction SilentlyContinue }
    try { if (Get-Command Remove-EventLog -ErrorAction SilentlyContinue) { Remove-EventLog -Source "ProjectHookFix" -ErrorAction SilentlyContinue } } catch { }
    Write-Output "ProjectHookFix completely uninstalled."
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

Write-Output ("ProjectHookFix Installer v" + $ScriptVersion)

# Variant pre-check before installing
$vInfo = Get-AcerNitroVariantInfo
Write-Output ("Detected system: Model='{0}', BaseBoard='{1}', BIOS='{2}', Variant='{3}'" -f $vInfo.Model, $vInfo.BaseBoard, $vInfo.BiosVer, $(if ($vInfo.Variant) { $vInfo.Variant } else { "UNKNOWN" }))
$supported  = @("ANV16-41")
$useSmbus   = @("ANV16-42", "ANV16-61", "ANV17-41", "ANV17-61", "ANV16S-71", "ANV16-71")
$useActp    = @("ANV15-41", "ANV15-42", "ANV15-A31", "ANV16S-41", "ANV16S-61", "ANV15-51", "ANV15-52", "ANV16-72", "ANV17-I31")
$factory180 = @("ANV16-A31")

if ($vInfo.Variant -notin $supported) {
    $msg = if ($vInfo.Variant -in $useSmbus) {
        "Detected $($vInfo.Variant) (locked Compal EC Flash ROM 0xFF). Do NOT install ProjectHookFix (causes ~60W fallback) - use SmbusIinFix instead!"
    } elseif ($vInfo.Variant -in $useActp) {
        "Detected $($vInfo.Variant) (Quanta EC). Do NOT install ProjectHookFix - use ACTPFix instead!"
    } elseif ($vInfo.Variant -in $factory180) {
        "Detected $($vInfo.Variant) which ships with factory 180W (ACTP=0x07) - no fix needed."
    } else {
        "System variant '$($vInfo.Variant)' (Model='$($vInfo.Model)') is not in the verified ProjectHookFix list ($($supported -join ', '))."
    }
    if (-not $Force) {
        throw ("VARIANT SAFETY ABORT: " + $msg + " Pass -Force to override.")
    }
    Write-Warning ("Variant check overridden with -Force: " + $msg)
}

Write-Output ""
Write-Output "Platform : ANV16-41 (16-inch AMD Phoenix/Hawk, Compal ProjectHookDxe, GPU TGP up to 85W, stock 135W brick)"
Write-Output ""

$IsInteractiveShell = [Environment]::UserInteractive -and (@([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' }).Count -eq 0)
if (($Interactive -or (-not $PSBoundParameters.ContainsKey("TargetValue"))) -and $IsInteractiveShell) {
    Write-Output "Select Compal EC[0x04] power profile:"
    Write-Output "  [1] 180W (0x08) [RECOMMENDED FOR 180W BRICK] - Safe ceiling for 180W & 230W adapters"
    Write-Output "  [2] 230W (0x0A) [230W BRICK REQUIRED]        - Matches original ANV16-41 BIOS 1.04 factory code"
    while ($true) {
        $ans = Read-Host "Choose profile [1-2] (Enter = 1 [180W / 0x08])"
        if ([string]::IsNullOrWhiteSpace($ans) -or $ans.Trim() -eq "1" -or $ans.Trim() -match '^(180w|0x08)$') {
            $TargetValue = 0x08; break
        }
        if ($ans.Trim() -eq "2" -or $ans.Trim() -match '^(230w|0x0a)$') {
            $TargetValue = 0x0A; break
        }
        Write-Output "Invalid selection. Enter 1 (180W) or 2 (230W)."
    }
}

if (($TargetValue -notin @(0x08, 0x0A)) -and (-not $Force)) {
    throw ("Safety abort: TargetValue 0x{0:X2} is not in the safe ANV16-41 allowlist (0x08 = 180W, 0x0A = 230W)." -f $TargetValue)
}

New-Item -ItemType Directory -Path $installDir -Force | Out-Null
Remove-LegacyUpstreamUpdaterArtifacts

# Migrate LpcACPIEC.bin from older install folders if present
foreach ($oldFolder in @("ECLimitFix", "EC Limit Fix")) {
    $oldDir = Join-Path $env:ProgramData $oldFolder
    if (Test-Path $oldDir) {
        $oldBlob = Join-Path $oldDir "LpcACPIEC.bin"
        $targetBlob = Join-Path $installDir "LpcACPIEC.bin"
        if ((Test-Path $oldBlob) -and -not (Test-Path $targetBlob)) {
            Copy-Item -Path $oldBlob -Destination $targetBlob -Force -ErrorAction SilentlyContinue
        }
    }
}

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

$sourceScript = Join-Path $baseDir "projecthookfix_pawnio.ps1"
if (-not (Test-Path $sourceScript)) { $sourceScript = Join-Path (Get-Location).Path "projecthookfix_pawnio.ps1" }
if (-not (Test-Path $sourceScript)) {
    throw "projecthookfix_pawnio.ps1 not found next to installer or in current folder"
}
$script = Join-Path $installDir "projecthookfix_pawnio.ps1"
if ($sourceScript -ne $script) { Copy-Item -Path $sourceScript -Destination $script -Force }

$sourceInstaller = Join-Path $baseDir "install_projecthookfix_task.ps1"
if ((Test-Path $sourceInstaller) -and ($sourceInstaller -ne (Join-Path $installDir "install_projecthookfix_task.ps1"))) {
    Copy-Item -Path $sourceInstaller -Destination (Join-Path $installDir "install_projecthookfix_task.ps1") -Force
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
        New-EventLog -LogName Application -Source "ProjectHookFix" -ErrorAction Stop | Out-Null
    }
} catch { }

foreach ($existingName in @($taskName, "EC Limit Fix (PawnIO)")) {
    if (Get-ScheduledTask -TaskName $existingName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $existingName -Confirm:$false
    }
}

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
    <Description>ProjectHookFix - Raises Compal ANV16-41 EC RAM 0x04 power limit via PawnIO.</Description>
    <Author>ProjectHookFix</Author>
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
Write-Output ("Log    : " + (Join-Path $installDir "projecthookfix.log"))
Write-Output ("Upstream check: powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`" -CheckUpstream")
Write-Output ("Remove : powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $installDir 'install_projecthookfix_task.ps1')`" -Uninstall")
