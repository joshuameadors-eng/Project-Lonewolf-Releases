@echo off
setlocal EnableDelayedExpansion
title FirstBase - For Internal Use Only - WinPE

::  FirstBase - WinPE auto-deploy bootstrap
::  Injected into boot.wim at Windows\System32\startnet.cmd by LoneWolf.Provisioner.
::  Calls wpeinit, runs UEFI preflight, then finds FirstBase\Deploy\TechInstall.cmd on the data partition.
::  Intentionally QUIET: no banner or per-step console chatter (all status goes to %FBLOG%).
::  TechInstall.cmd renders its own progress; startnet only speaks on a fatal not-found.

set "FB_STARTNET_REV=2026-12-18.2"

if /I "%~1"=="--scan-test" (
    set "FBTECH="
    call :FB_SCAN_ROOT "%~2"
    if defined FBTECH (
        echo FOUND !FBTECH!
        exit /b 0
    )
    echo MISS
    exit /b 1
)
if /I "%~1"=="--launch-test" (
    set "FBTECH="
    set "FB_PERSIST_ROOT=%~2"
    set "FBLOG=%TEMP%\fb-launch-test.log"
    echo launch-test>"%TEMP%\fb-launch-test.log"
    call :FB_SCAN_ROOT "%~2"
    if not defined FBTECH (
        echo MISS
        exit /b 1
    )
    call :FB_PERSIST_FOR "!FBTECH!"
    call "!FBTECH!"
    echo LAUNCHED !FBTECH!
    exit /b 0
)

::  %TEMP% is not guaranteed to point at an existing directory this early - wpeinit has
::  not run yet. An unresolvable log path makes every ">" / ">>" below print "The system
::  cannot find the path specified." on the console, which is the chatter this script is
::  supposed to avoid. Validate it and fall back to X:\ (the WinPE RAM disk root, which
::  always exists). Every log write also carries 2>nul so a late failure stays silent.
set "FB_TMPD=X:"
if defined TEMP if exist "%TEMP%\." set "FB_TMPD=%TEMP%"
set "FBLOG=%FB_TMPD%\FirstBase-winpe.log"
echo [%DATE% %TIME%] WinPE-Startnet.cmd started rev=%FB_STARTNET_REV% > "%FBLOG%" 2>nul
echo [%DATE% %TIME%] SystemRoot=%SystemRoot% TEMP=%TEMP% FBLOG=%FBLOG% >> "%FBLOG%" 2>nul

REM Snapdragon-safe bootstrap:
REM - Do NOT launch WinPeUi until TechInstall is found (fullscreen splash hid hangs).
REM - Do NOT run diskpart/mountvol/where/tasklist before a simple letter scan
REM   (those calls hang forever when USB-C/XHCI PnP is wedged).
REM - Console stays visible via winpeshl: cmd /k startnet.cmd
echo.
echo  FirstBase startnet rev=%FB_STARTNET_REV%
echo  Log: %FBLOG%
echo  Scanning drive letters for TechInstall (no diskpart/wpeinit yet)...
echo [%DATE% %TIME%] hang-safe scan begin >> "%FBLOG%" 2>nul

call :FB_PAUSE_IF_MARKED pre-scan

set /a FB_TRY=0
:FIND_TECH_SAFE
set /a FB_TRY+=1
echo  scan !FB_TRY!/10...
echo [%DATE% %TIME%] scan attempt !FB_TRY! >> "%FBLOG%" 2>nul
call :FB_SCAN
call :FB_PERSIST_ANY
if defined FBTECH goto :FOUND_TECH
ping -n 3 127.0.0.1 >nul
if !FB_TRY! LSS 10 goto :FIND_TECH_SAFE

REM Last resort: short wpeinit, then one more letter-only scan. Still no diskpart.
echo  TechInstall not found. Trying brief wpeinit (20s), then rescan...
echo [%DATE% %TIME%] brief wpeinit start >> "%FBLOG%" 2>nul
start "FbWpeInit" /b wpeinit.exe >nul 2>&1
ping -n 21 127.0.0.1 >nul
taskkill /IM wpeinit.exe /F >nul 2>&1
echo [%DATE% %TIME%] brief wpeinit done >> "%FBLOG%" 2>nul
call :FB_SCAN
call :FB_PERSIST_ANY
if defined FBTECH goto :FOUND_TECH

echo [%DATE% %TIME%] FATAL: TechInstall.cmd not found (hang-safe path). >> "%FBLOG%" 2>nul
call :FB_PERSIST_ANY
echo.
echo  FATAL: FirstBase - TechInstall.cmd not found on any lettered volume.
echo  USB may not be lettered (Snapdragon USB-C/XHCI). Log: %FBLOG%
echo  Try: dir D:\FirstBase\Deploy   and   mountvol
echo  Debug shell follows.
cmd.exe /k
exit /b 1

REM ---- Scan every letter. dir /a-d sees Hidden+System FirstBase\Deploy. ----
:FB_SCAN
set "FBTECH="
for %%D in (A B C D E F G H I J K L M N O P Q R S T U V W X Y Z) do (
    if not defined FBTECH call :FB_SCAN_ROOT "%%D:"
)
goto :eof

:FB_SCAN_ROOT
set "FB_ROOT=%~1"
if "!FB_ROOT:~-1!"=="\" set "FB_ROOT=!FB_ROOT:~0,-1!"
if not defined FBTECH call :FB_NOTE "!FB_ROOT!\FirstBase\Deploy\TechInstall.cmd"
if not defined FBTECH call :FB_NOTE "!FB_ROOT!\FirstBase\Deploy\TechInstall-Install.cmd"
if not defined FBTECH call :FB_NOTE "!FB_ROOT!\Deploy\TechInstall.cmd"
if not defined FBTECH call :FB_NOTE "!FB_ROOT!\Deploy\TechInstall-Install.cmd"
if not defined FBTECH call :FB_NOTE "!FB_ROOT!\TechInstall.cmd"
goto :eof

:FB_NOTE
if defined FBTECH goto :eof
dir /a-d /b "%~1" >nul 2>&1
if not errorlevel 1 set "FBTECH=%~1"
goto :eof

:FB_LETTER_VOLUMES
REM Prefer mountvol first. Blind diskpart "select volume N / assign" can hang forever
REM on Snapdragon when USB-C/XHCI is down (Surface filter packs on Dell/HP).
echo [%DATE% %TIME%] letter: mountvol pass >> "%FBLOG%" 2>nul
call :FB_MOUNT_UNLETTERED
call :FB_DISKPART_TIMEOUT
goto :eof

:FB_DISKPART_TIMEOUT
REM One short automount/rescan/list. Never loop select-volume 0-25 synchronously.
set "FB_DPSCRIPT=%FB_TMPD%\fb-rescan.txt"
(
    echo automount enable
    echo rescan
    echo list volume
) > "%FB_DPSCRIPT%" 2>nul
set "FB_DP_OUT=%FB_TMPD%\fb-diskpart.out"
del "%FB_DP_OUT%" >nul 2>&1
start "FbDiskPart" /b cmd /c ""!FB_DISKPART!" /s "%FB_DPSCRIPT%" > "%FB_DP_OUT%" 2>&1"
set /a FB_DP_WAIT=0
:FB_DP_WAIT_LOOP
ping -n 2 127.0.0.1 >nul
set /a FB_DP_WAIT+=1
if exist "%FB_DP_OUT%" (
    findstr /i /c:"Volume ###" "%FB_DP_OUT%" >nul 2>&1
    if not errorlevel 1 goto :FB_DP_WAIT_DONE
)
tasklist /FI "IMAGENAME eq diskpart.exe" 2>nul | find /I "diskpart.exe" >nul
if errorlevel 1 goto :FB_DP_WAIT_DONE
if !FB_DP_WAIT! LSS 15 goto :FB_DP_WAIT_LOOP
echo [%DATE% %TIME%] diskpart hung - killing >> "%FBLOG%" 2>nul
taskkill /IM diskpart.exe /F >nul 2>&1
:FB_DP_WAIT_DONE
if exist "%FB_DP_OUT%" type "%FB_DP_OUT%" >> "%FBLOG%" 2>nul
del "%FB_DPSCRIPT%" >nul 2>&1
del "%FB_DP_OUT%" >nul 2>&1
goto :eof

:FB_RESCAN
call :FB_DISKPART_TIMEOUT
goto :eof

REM mountvol lines are indented. A volume with no mount point is invisible to A-Z.
:FB_MOUNT_UNLETTERED
set "FB_MV=%FB_TMPD%\fb-mountvol.txt"
mountvol > "%FB_MV%" 2>nul
set "FB_GUID="
for /f "usebackq delims=" %%L in ("%FB_MV%") do (
    set "FB_LINE=%%L"
    set "FB_TRIM=!FB_LINE!"
    for /f "tokens=* delims= " %%T in ("!FB_LINE!") do set "FB_TRIM=%%T"
    if "!FB_TRIM:~0,11!"=="\\?\Volume{" (
        set "FB_GUID=!FB_TRIM!"
    ) else if defined FB_GUID (
        echo !FB_TRIM! | findstr /i /c:"NO MOUNT POINTS" >nul
        if not errorlevel 1 call :FB_MOUNT_ONE "!FB_GUID!"
        set "FB_GUID="
    )
)
del "%FB_MV%" >nul 2>&1
goto :eof

:FB_MOUNT_ONE
set "FB_FREE="
for %%L in (D E F G H I J K L M N O P Q R S T U V W Y Z) do (
    if not defined FB_FREE (
        dir %%L:\ >nul 2>&1
        if errorlevel 1 set "FB_FREE=%%L:"
    )
)
if not defined FB_FREE goto :eof
mountvol !FB_FREE! %~1 >nul 2>&1
echo [%DATE% %TIME%] mountvol !FB_FREE! %~1 >> "%FBLOG%" 2>nul
goto :eof

:FB_PERSIST_FOR
set "FB_HIT=%~1"
if defined FB_PERSIST_ROOT (
    set "FB_LOGVOL=!FB_PERSIST_ROOT!"
) else (
    for %%P in ("!FB_HIT!") do set "FB_LOGVOL=%%~dP"
)
if "!FB_LOGVOL:~-1!"=="\" set "FB_LOGVOL=!FB_LOGVOL:~0,-1!"
call :FB_WRITE_LOG "!FB_LOGVOL!"
goto :eof

:FB_PERSIST_ANY
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
    dir /a-d /b "%%D:\FirstBase\Deploy\TechInstall.cmd" >nul 2>&1
    if not errorlevel 1 (
        call :FB_WRITE_LOG "%%D:"
        goto :eof
    )
    dir /a /b "%%D:\sources" >nul 2>&1
    if not errorlevel 1 (
        call :FB_WRITE_LOG "%%D:"
        goto :eof
    )
)
goto :eof

:FB_WRITE_LOG
set "FB_LOGDIR=%~1\FirstBase-Logs"
if not exist "!FB_LOGDIR!\" mkdir "!FB_LOGDIR!" >nul 2>&1
attrib -H -S "!FB_LOGDIR!" >nul 2>&1
copy /y "%FBLOG%" "!FB_LOGDIR!\FirstBase-winpe.log" >nul 2>&1
echo [%DATE% %TIME%] persisted !FB_LOGDIR!\FirstBase-winpe.log >> "%FBLOG%" 2>nul
goto :eof

:FOUND_TECH
echo [%DATE% %TIME%] Found deploy entry point: !FBTECH! >> "%FBLOG%" 2>nul
call :FB_PERSIST_FOR "!FBTECH!"
REM Splash only after USB is found so it cannot hide a Snapdragon hang.
call :FB_LAUNCH_WINPE_UI_X
REM USB fallback if boot.wim did not contain WinPeUi (older inject / missing publish).
for %%P in ("!FBTECH!") do set "FB_DEPLOY_DIR=%%~dpP"
if exist "!FB_DEPLOY_DIR!Launch-FbWinPeUiEarly.cmd" (
    echo [%DATE% %TIME%] USB WinPeUi launch helper from !FB_DEPLOY_DIR! >> "%FBLOG%" 2>nul
    call "!FB_DEPLOY_DIR!Launch-FbWinPeUiEarly.cmd" "!FB_DEPLOY_DIR!"
    echo [%DATE% %TIME%] USB WinPeUi launch returned: !ERRORLEVEL! >> "%FBLOG%" 2>nul
)
call :FB_PERSIST_FOR "!FBTECH!"
echo [%DATE% %TIME%] Launching: !FBTECH! >> "%FBLOG%" 2>nul
call :FB_PERSIST_FOR "!FBTECH!"
call "!FBTECH!"
echo [%DATE% %TIME%] TechInstall.cmd returned: !ERRORLEVEL! >> "%FBLOG%" 2>nul
call :FB_PERSIST_FOR "!FBTECH!"
exit /b !ERRORLEVEL!

:: -- FB_PAUSE_IF_MARKED : optional debug shell when FirstBase-PAUSE.txt exists -----
:FB_PAUSE_IF_MARKED
set "_FB_PAUSE_WHEN=%~1"
set "_FB_PAUSE_HIT="
if exist "X:\FirstBase-PAUSE.txt" set "_FB_PAUSE_HIT=X:\FirstBase-PAUSE.txt"
if not defined _FB_PAUSE_HIT (
    for %%P in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
        if not defined _FB_PAUSE_HIT if exist "%%P:\FirstBase-PAUSE.txt" set "_FB_PAUSE_HIT=%%P:\FirstBase-PAUSE.txt"
    )
)
if not defined _FB_PAUSE_HIT goto :eof
echo [%DATE% %TIME%] FirstBase-PAUSE (!_FB_PAUSE_WHEN!) via !_FB_PAUSE_HIT! >> "%FBLOG%" 2>nul
echo [FirstBase-PAUSE] !_FB_PAUSE_WHEN! debug shell. Log: %FBLOG%
echo [FirstBase-PAUSE] Remove FirstBase-PAUSE.txt when done, then type exit.
cmd.exe /k
goto :eof

:: -- FB_KILL_WINPE_UI : drop splash so a debug shell is not covered ---------------
:FB_KILL_WINPE_UI
taskkill /IM LoneWolf.WinPeUi.exe /F >nul 2>&1
if exist "X:\FirstBase-WinPeUi.started" del /f /q "X:\FirstBase-WinPeUi.started" >nul 2>&1
goto :eof

:: -- FB_UI_DETAIL : update splash detail text without full deploy shell ----------
:FB_UI_DETAIL
set "FB_UI_STATE=X:\FirstBase-DeployUi.json"
if not exist "!FB_UI_STATE!" goto :eof
> "!FB_UI_STATE!" echo {"Workflow":"","Dev":false,"PayloadVersion":"","ImageBuildDate":"","PhaseLabel":"Windows installation","OverallPercent":0,"WpfHost":true,"Steps":[],"Current":0,"Detail":"%~1","Status":"running","Message":"","Spin":0,"SplashDone":false}
goto :eof

:: -- FB_LAUNCH_WINPE_UI_X : start splash from boot.wim copy on X:\ ---------------
:FB_LAUNCH_WINPE_UI_X
set "FB_X_UI=X:\FirstBase\WinPeUi"
set "FB_X_EXE=!FB_X_UI!\LoneWolf.WinPeUi.exe"
if not exist "!FB_X_EXE!" (
    echo [%DATE% %TIME%] WinPeUi not in boot.wim at !FB_X_EXE! - will try USB later >> "%FBLOG%" 2>nul
    goto :eof
)
set "FB_UI_FLAG=X:\FirstBase-WinPeUi.started"
if exist "!FB_UI_FLAG!" (
    echo [%DATE% %TIME%] WinPeUi already flagged started >> "%FBLOG%" 2>nul
    goto :eof
)
set "FB_UI_STATE=X:\FirstBase-DeployUi.json"
> "!FB_UI_STATE!" echo {"Workflow":"","Dev":false,"PayloadVersion":"","ImageBuildDate":"","PhaseLabel":"Windows installation","OverallPercent":0,"WpfHost":true,"Steps":[],"Current":0,"Detail":"Starting...","Status":"running","Message":"","Spin":0,"SplashDone":false}
echo [%DATE% %TIME%] Launching WinPeUi from boot.wim !FB_X_EXE! >> "%FBLOG%" 2>nul
start "LoneWolfWinPeUi" /D "!FB_X_UI!" "LoneWolf.WinPeUi.exe" --state-file "!FB_UI_STATE!"
echo started> "!FB_UI_FLAG!" 2>nul
goto :eof
