@echo off
setlocal enabledelayedexpansion

:: =========================================================
:: Auto-Elevate to Administrator (UAC Prompt)
:: =========================================================
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting administrative privileges...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

set "LOG=%temp%\cleanup_debug.log"
echo Cleanup started at %date% %time% > "%LOG%"
echo Administrative privileges confirmed. Starting full cleanup...
echo ---------------------------------------------------------

:: 1. Clear User Temp Folder (%temp%)
echo [1/12] Cleaning User Temp Folder...
del /q /f /s /a "%temp%\*.*" >nul 2>&1
for /d %%i in ("%temp%\*") do rmdir /q /s "%%i" >nul 2>&1

:: 2. Clear System Temp Folder (C:\Windows\Temp)
echo [2/12] Cleaning System Temp Folder...
del /q /f /s /a "C:\Windows\Temp\*.*" >nul 2>&1
for /d %%i in ("C:\Windows\Temp\*") do rmdir /q /s "%%i" >nul 2>&1

:: 3. Clear Prefetch Folder
echo [3/12] Cleaning Prefetch Folder...
del /q /f /s /a "C:\Windows\Prefetch\*.*" >nul 2>&1
for /d %%i in ("C:\Windows\Prefetch\*") do rmdir /q /s "%%i" >nul 2>&1

:: 4. Clear Windows Update Cache ^& Delivery Optimization
echo [4/12] Cleaning Windows Update Cache ^& Delivery Optimization...
net stop wuauserv >nul 2>&1
net stop bits >nul 2>&1
net stop DoSvc >nul 2>&1

if exist "C:\Windows\SoftwareDistribution\Download" (
    del /q /f /s /a "C:\Windows\SoftwareDistribution\Download\*.*" >nul 2>&1
    for /d %%i in ("C:\Windows\SoftwareDistribution\Download\*") do rmdir /q /s "%%i" >nul 2>&1
)

if exist "C:\ProgramData\Microsoft\Network\Downloader" (
    del /q /f /s /a "C:\ProgramData\Microsoft\Network\Downloader\*.*" >nul 2>&1
)

net start DoSvc >nul 2>&1
net start wuauserv >nul 2>&1
net start bits >nul 2>&1

:: 5. Clear Windows Log Files
echo [5/12] Cleaning Windows Log Files...
del /q /f /s /a "C:\Windows\Logs\*.*" >nul 2>&1
for /d %%i in ("C:\Windows\Logs\*") do rmdir /q /s "%%i" >nul 2>&1

:: 6. Clear DriverStore Temp Folder (C:\Windows\System32\DriverStore\Temp)
echo [6/12] Cleaning DriverStore Temp Folder...
if exist "C:\Windows\System32\DriverStore\Temp" (
    del /q /f /s /a "C:\Windows\System32\DriverStore\Temp\*.*" >nul 2>&1
    for /d %%i in ("C:\Windows\System32\DriverStore\Temp\*") do rmdir /q /s "%%i" >nul 2>&1
)

:: 7. Clear Crash Dumps ^& Windows Error Reporting Logs
echo [7/12] Cleaning Crash Dumps ^& Error Reporting...
if exist "C:\Windows\Minidump" (
    del /q /f /s /a "C:\Windows\Minidump\*.*" >nul 2>&1
)
if exist "C:\Windows\memory.dmp" (
    del /q /f /a "C:\Windows\memory.dmp" >nul 2>&1
)
for /d %%U in ("C:\Users\*") do (
    if exist "%%U\AppData\Local\CrashDumps" (
        del /q /f /s /a "%%U\AppData\Local\CrashDumps\*.*" >nul 2>&1
        for /d %%d in ("%%U\AppData\Local\CrashDumps\*") do rmdir /q /s "%%d" >nul 2>&1
    )
)

:: 8. Clear Explorer Thumbnail Cache
echo [8/12] Cleaning Explorer Thumbnail Cache...
taskkill /f /im explorer.exe >nul 2>&1
if exist "%localappdata%\Microsoft\Windows\Explorer" (
    del /q /f /a "%localappdata%\Microsoft\Windows\Explorer\thumbcache_*.db" >nul 2>&1
    del /q /f /a "%localappdata%\Microsoft\Windows\Explorer\iconcache_*.db" >nul 2>&1
)
start explorer.exe

:: 9. Stop Explorer, Delete $Recycle.Bin on All Local Fixed Drives, Then Restart Explorer
echo [9/12] Deleting $Recycle.Bin on all local drives...
taskkill /f /im explorer.exe >nul 2>&1

for /f "delims=" %%D in ('powershell -NoProfile -Command "Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Select-Object -ExpandProperty DeviceID"') do (
    set "DRV=%%D"
    set "RB=!DRV!\$Recycle.Bin"
    if exist "!RB!" (
        echo     Deleting !RB! ...
        echo === RB Delete for !RB! === >> "%LOG%"
        takeown /f "!RB!" /r /d y >> "%LOG%" 2>&1
        icacls "!RB!" /setowner Everyone /t /c >> "%LOG%" 2>&1
        icacls "!RB!" /grant Everyone:^(OI^)^(CI^)F /t /c >> "%LOG%" 2>&1
        attrib -s -h -r "!RB!" /s /d >> "%LOG%" 2>&1
        rd /s /q "!RB!" >> "%LOG%" 2>&1
    )
)

start explorer.exe

:: 10. Set Owner to Everyone (Recursive) + Full Control + Delete in System Volume Information on All Drives
echo [10/12] Processing System Volume Information on all local drives...
net stop vss >nul 2>&1
net stop swprv >nul 2>&1
net stop wsearch >nul 2>&1
net stop TrkWks >nul 2>&1

vssadmin delete shadows /all /quiet >> "%LOG%" 2>&1

for /f "delims=" %%D in ('powershell -NoProfile -Command "Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Select-Object -ExpandProperty DeviceID"') do (
    set "DRV=%%D"
    set "SVI=!DRV!\System Volume Information"
    if exist "!SVI!" (
        echo     Processing !SVI! ...
        echo === SVI Cleanup for !SVI! === >> "%LOG%"
        takeown /f "!SVI!" /r /d y >> "%LOG%" 2>&1
        icacls "!SVI!" /setowner Everyone /t /c >> "%LOG%" 2>&1
        icacls "!SVI!" /grant Everyone:^(OI^)^(CI^)F /t /c >> "%LOG%" 2>&1
        powershell -NoProfile -Command "$p='!SVI!'; Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue | ForEach-Object { attrib -s -h -r $_.FullName /s /d 2>$null; Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }" >> "%LOG%" 2>&1
        attrib +s +h "!SVI!" >> "%LOG%" 2>&1
    )
)

net start TrkWks >nul 2>&1
net start wsearch >nul 2>&1

:: 11. Disable Hibernation to Remove hiberfil.sys
echo [11/12] Disabling hibernation and removing hiberfil.sys...
powercfg /h off >nul 2>&1

:: 12. Run Windows Built-in Disk Cleanup (Silent Mode)
echo [12/12] Launching Windows Disk Cleanup Manager...
:: Tip: Run 'cleanmgr /sageset:1' once in Command Prompt to save your preferred cleanup checkboxes.
cleanmgr /sagerun:1

echo ---------------------------------------------------------
echo Cleanup Complete! Debug log saved to: %LOG%
pause
exit /b 0