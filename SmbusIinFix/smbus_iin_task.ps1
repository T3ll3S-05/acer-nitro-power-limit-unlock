# smbus_iin_task.ps1
# Version: 0.4.2-fork (based on upstream v0.3.0)
# Registers / manages the SmbusIinFix_Watchdog Scheduled Task.
# Triggers:
#   1. System Startup (Boot)
#   2. Any User Logon
#   3. Wake from Sleep / Hibernation (Power-Troubleshooter Event ID 1)
#   4. Modern Standby / Kernel-Power Resume (Kernel-Power Event IDs 107 & 507)
# Policy: MultipleInstancesPolicy = IgnoreNew (starts loop ONLY if not already running).

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Install", "Uninstall", "Enable", "Disable", "Status")]
    [string]$Action,
    [string]$InstallDir = "",
    [string]$TaskName   = "SmbusIinFix_Watchdog"
)

$ErrorActionPreference = "Stop"
$ScriptVersion = "0.4.2-fork"

if (-not $InstallDir) {
    $InstallDir = Join-Path $env:ProgramData "SmbusIinFix"
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
    throw "Run PowerShell as Administrator."
}

$daemonScript = Join-Path $InstallDir "smbus_iin_daemon.ps1"
$psExe        = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"

switch ($Action) {
    "Install" {
        if (-not (Test-Path $daemonScript)) {
            throw "Daemon script not found at: $daemonScript"
        }

        $xmlSafeDir    = [System.Security.SecurityElement]::Escape($InstallDir)
        $xmlSafeScript = [System.Security.SecurityElement]::Escape($daemonScript)
        $xmlSafePs     = [System.Security.SecurityElement]::Escape($psExe)

        $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>SmbusIinFix - Maintains TI BQ24780S Charger IC IIN_HOST limit via PawnIO EC SMBus on supported Compal Acer Nitro models.</Description>
    <Author>SmbusIinFix</Author>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT20S</Delay>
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
    <DisallowStartOnRemoteAppSession>false</DisallowStartOnRemoteAppSession>
    <UseUnifiedSchedulingEngine>true</UseUnifiedSchedulingEngine>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>6</Priority>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$xmlSafePs</Command>
      <Arguments>-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$xmlSafeScript"</Arguments>
      <WorkingDirectory>$xmlSafeDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($existing) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }

        Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force | Out-Null
        Write-Output "Scheduled Task '$TaskName' (v$ScriptVersion) registered (Startup, Logon, Sleep/Hibernation/Modern Standby Wake)."
    }

    "Uninstall" {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($existing) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Write-Output "Scheduled Task '$TaskName' removed."
        } else {
            Write-Output "Scheduled Task '$TaskName' was not installed."
        }
    }

    "Disable" {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $existing) { throw "Scheduled Task '$TaskName' is not installed." }
        Disable-ScheduledTask -TaskName $TaskName | Out-Null
        Write-Output "Auto-start task '$TaskName' DISABLED (will not start on boot/logon/wake)."
    }

    "Enable" {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $existing) { throw "Scheduled Task '$TaskName' is not installed." }
        Enable-ScheduledTask -TaskName $TaskName | Out-Null
        Write-Output "Auto-start task '$TaskName' ENABLED."
    }

    "Status" {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $existing) {
            Write-Output "Task        : NOT INSTALLED"
        } else {
            $info = Get-ScheduledTaskInfo -TaskName $TaskName
            Write-Output ("Task        : '{0}' (State={1}, LastRun={2}, LastResult=0x{3:X})" -f $TaskName, $existing.State, $info.LastRunTime, $info.LastTaskResult)
        }
    }
}
