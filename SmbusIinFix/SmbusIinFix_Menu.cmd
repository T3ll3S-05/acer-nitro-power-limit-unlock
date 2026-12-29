@echo off
setlocal EnableExtensions
title SmbusIinFix v0.4.6-fork - Launcher Menu

set "CTL=%~dp0smbus_iin_ctl.ps1"
if not exist "%CTL%" set "CTL=%ProgramData%\SmbusIinFix\smbus_iin_ctl.ps1"
if not exist "%CTL%" (
    echo [ERROR] smbus_iin_ctl.ps1 not found next to this script or in %ProgramData%\SmbusIinFix.
    pause
    exit /b 1
)

:menu
cls
echo ====================================================================
echo   SmbusIinFix v0.4.6-fork  ^|  Acer Nitro Compal EC Power Unlock
echo ====================================================================
echo.
echo   [1] Install / Upgrade Daemon      (Admin - Interactive Selector)
echo   [2] Live Power Monitor            (No Admin, 0 EC calls)
echo   [3] Persistent Stats ^& History    (No Admin, 0 EC calls)
echo   [4] Change Power Profile          (Admin - 150W / 160W / 170W / 180W)
echo   [5] Switch Mode: AlwaysOn         (Admin - Default Dual-Pace)
echo   [6] Switch Mode: Smart            (Admin - 0 EC Idle Mode)
echo   [7] Status ^& Hardware Diagnostic  (Admin)
echo   [8] Export Diagnostic Report      (No Admin - Sanitized for GitHub)
echo   [9] Model Recommendations         (No Admin)
echo   [U] Check Upstream Release        (No Admin, Read-Only)
echo   [X] Uninstall SmbusIinFix         (Admin)
echo   [0] Exit
echo.
set "choice="
set /p "choice=Select an option: "

if /i "%choice%"=="1" goto do_install
if /i "%choice%"=="2" goto do_power
if /i "%choice%"=="3" goto do_stats
if /i "%choice%"=="4" goto do_profile
if /i "%choice%"=="5" goto do_alwayson
if /i "%choice%"=="6" goto do_smart
if /i "%choice%"=="7" goto do_status
if /i "%choice%"=="8" goto do_report
if /i "%choice%"=="9" goto do_recommend
if /i "%choice%"=="U" goto do_upstream
if /i "%choice%"=="X" goto do_uninstall
if /i "%choice%"=="0" exit /b 0
goto menu

:do_install
echo.
echo Launching elevated installer...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','Install','-Interactive')"
goto menu

:do_power
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%CTL%" -Action Power
goto menu

:do_stats
cls
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%CTL%" -Action Stats -Tail 15
echo.
pause
goto menu

:do_profile
echo.
echo Launching elevated profile selector...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','SetProfile','-Interactive')"
goto menu

:do_alwayson
echo.
echo Switching to AlwaysOn (Dual-Pace)...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','SetMode','-Mode','AlwaysOn')"
goto menu

:do_smart
echo.
echo Switching to Smart (EcoStandby 0 EC Idle)...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','SetMode','-Mode','Smart')"
goto menu

:do_status
echo.
echo Launching elevated Status ^& Hardware Diagnostic...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','Status')"
goto menu

:do_report
cls
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%CTL%" -Action ExportReport
echo.
pause
goto menu

:do_recommend
cls
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%CTL%" -Action Recommend
echo.
pause
goto menu

:do_upstream
cls
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%CTL%" -Action CheckUpstream
echo.
pause
goto menu

:do_uninstall
echo.
echo Launching elevated uninstaller...
cd /d "%SystemDrive%\"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:CTL + [char]34),'-Action','Uninstall')"
exit /b 0
