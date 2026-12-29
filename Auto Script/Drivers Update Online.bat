@echo off
:: Check for Administrator privileges and elevate if not already admin
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting administrative privileges...
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

echo ========================================================
echo       Online Driver Updater (Windows Update)
echo ========================================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
    "Write-Host 'Checking/Installing PSWindowsUpdate module...' -ForegroundColor Cyan; " ^
    "if (!(Get-Module -ListAvailable -Name PSWindowsUpdate)) { " ^
    "    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction SilentlyContinue; " ^
    "    Set-PSRepository -Name 'PSGallery' -InstallationPolicy Trusted -ErrorAction SilentlyContinue; " ^
    "    Install-Module -Name PSWindowsUpdate -Force; " ^
    "} " ^
    "Import-Module PSWindowsUpdate; " ^
    "Write-Host 'Scanning and downloading online driver updates...' -ForegroundColor Green; " ^
    "Install-WindowsUpdate -Category 'Drivers' -AcceptAll -AutoReboot"

echo.
echo ========================================================
echo Process completed.
echo ========================================================
pause