@echo off
:: ============================================================================
:: fb-im.cmd -- FirstBase technician tool
::
:: Usage:
::   fb-im.cmd   -> always open the LoneWolf WPF technician window
::
:: Copies fb-im.ps1 off the USB stick, then starts ONE PowerShell LaunchHost
:: window (ASCII brand + Loading...). That host opens Hidden WPF and exits.
:: Elevation targets PowerShell (not this cmd) so a second console never opens.
:: Do not EnableDelayedExpansion: UsbToolsDir quotes break under !.
:: ============================================================================
setlocal EnableExtensions

:: -------- PS resolution (WinPE-safe) ----------------------------------------
set "FB_PS="
if exist "X:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" set "FB_PS=X:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined FB_PS if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" set "FB_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined FB_PS if exist "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" set "FB_PS=C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined FB_PS for /f "tokens=* delims= " %%P in ('where powershell.exe 2^>nul') do (
    if not defined FB_PS if exist "%%~fP" set "FB_PS=%%~fP"
)

if not defined FB_PS (
    echo.
    echo  [ERROR] powershell.exe not found.
    echo          Install Windows PowerShell 5.1 and try again.
    echo.
    exit /b 1
)

:: -------- Locate the PS backbone ---------------------------------------------
set "FB_IM_PS1="
if exist "%~dp0FirstBase\WUPayload\Tools\fb-im.ps1" set "FB_IM_PS1=%~dp0FirstBase\WUPayload\Tools\fb-im.ps1"
if not defined FB_IM_PS1 if exist "%~dp0WUPayload\Tools\fb-im.ps1" set "FB_IM_PS1=%~dp0WUPayload\Tools\fb-im.ps1"
if not defined FB_IM_PS1 if exist "%~dp0Tools\fb-im.ps1" set "FB_IM_PS1=%~dp0Tools\fb-im.ps1"
if not defined FB_IM_PS1 if exist "%~dp0fb-im.ps1" set "FB_IM_PS1=%~dp0fb-im.ps1"

if not defined FB_IM_PS1 (
    echo.
    echo  [ERROR] fb-im.ps1 not found.
    echo          Looked in FirstBase\WUPayload\Tools\, WUPayload\Tools\, Tools\
    echo          and alongside this file, relative to %~dp0
    echo.
    exit /b 1
)

:: -------- Launch log ---------------------------------------------------------
set "FB_USB_DRIVE=%~d0"
if not exist "%FB_USB_DRIVE%\FirstBase-Logs\" mkdir "%FB_USB_DRIVE%\FirstBase-Logs" >nul 2>&1
attrib -H -S "%FB_USB_DRIVE%\FirstBase-Logs" >nul 2>&1
set "FB_IM_LOG=%FB_USB_DRIVE%\FirstBase-Logs\fb-im-last-launch.log"
> "%FB_IM_LOG%" echo %DATE% %TIME% fb-im.cmd start
>>"%FB_IM_LOG%" echo self=%~f0
>>"%FB_IM_LOG%" echo cwd=%CD%
>>"%FB_IM_LOG%" echo ps=%FB_PS%
>>"%FB_IM_LOG%" echo ps1=%FB_IM_PS1%

for %%I in ("%FB_IM_PS1%") do set "FB_IM_USB_TOOLS=%%~dpI"
set "FB_IM_USB_TOOLS=%FB_IM_USB_TOOLS:~0,-1%"
>>"%FB_IM_LOG%" echo usbTools=%FB_IM_USB_TOOLS%

:: Local host folder. RunAs + USB cwd is Access denied on other PCs.
if defined LOCALAPPDATA (
    set "FB_IM_HOST=%LOCALAPPDATA%\FirstBase\fb-im"
) else (
    set "FB_IM_HOST=%TEMP%\FirstBase-fb-im"
)
if not defined FB_IM_HOST set "FB_IM_HOST=%SystemRoot%\Temp\FirstBase-fb-im"
if not exist "%FB_IM_HOST%\" mkdir "%FB_IM_HOST%" >nul 2>&1
if not exist "%FB_IM_HOST%\" (
    echo.
    echo  [ERROR] Could not create local host folder:
    echo          %FB_IM_HOST%
    echo.
    exit /b 1
)

attrib -R "%FB_IM_PS1%" >nul 2>&1
copy /Y "%FB_IM_PS1%" "%FB_IM_HOST%\fb-im.ps1" >nul
if not exist "%FB_IM_HOST%\fb-im.ps1" (
    echo.
    echo  [ERROR] Could not copy fb-im.ps1 off the USB stick.
    echo          From: %FB_IM_PS1%
    echo          To:   %FB_IM_HOST%\fb-im.ps1
    echo.
    exit /b 1
)
>>"%FB_IM_LOG%" echo host=%FB_IM_HOST%

:: -------- Start ONE PowerShell host; this cmd exits immediately --------------
:: Elevate the host when needed. Do not elevate this .cmd (that left Terminal +
:: PowerShell both open). No /wait: parent console closes; LaunchHost is alone.
net session >nul 2>&1
if %errorlevel% neq 0 (
    rem UAC on PowerShell LaunchHost only. Env vars avoid nested-quote breakage.
    echo  Requesting administrator privileges...
    set "FB_PS=%FB_PS%"
    set "FB_IM_HOST=%FB_IM_HOST%"
    set "FB_IM_USB_TOOLS=%FB_IM_USB_TOOLS%"
    "%FB_PS%" -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:FB_PS -WorkingDirectory $env:FB_IM_HOST -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $env:FB_IM_HOST 'fb-im.ps1'),'-LaunchHost','-UsbToolsDir',$env:FB_IM_USB_TOOLS) -Verb RunAs"
    >>"%FB_IM_LOG%" echo launched=elevated-host
    exit /b 0
)

start "FirstBase" "%FB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%FB_IM_HOST%\fb-im.ps1" -LaunchHost -UsbToolsDir "%FB_IM_USB_TOOLS%"
>>"%FB_IM_LOG%" echo launched=admin-host
exit /b 0
