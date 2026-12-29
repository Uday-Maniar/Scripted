@echo off
:: Check for Administrator privileges and elevate if not already admin
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting administrative privileges...
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

echo ========================================================
echo        Online Driver Updater & Staging Tool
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
    "$DesktopPath = [Environment]::GetFolderPath('Desktop'); " ^
    "$DriverFolder = Join-Path $DesktopPath 'Drivers'; " ^
    "if (!(Test-Path -Path $DriverFolder)) { " ^
    "    New-Item -ItemType Directory -Path $DriverFolder | Out-Null; " ^
    "    Write-Host 'Created Drivers folder on Desktop.' -ForegroundColor Green; " ^
    "} " ^
    "Write-Host 'Scanning and downloading online driver updates...' -ForegroundColor Cyan; " ^
    "Get-WindowsUpdate -Category 'Drivers' -Download -AcceptAll; " ^
    "Write-Host 'Copying downloaded driver files to Desktop\Drivers...' -ForegroundColor Cyan; " ^
    "$WUCache = 'C:\Windows\SoftwareDistribution\Download'; " ^
    "if (Test-Path $WUCache) { " ^
    "    Get-ChildItem -Path $WUCache -Recurse -File | Where-Object { $_.Extension -match '\.cab|\.msu|\.exe|\.inf' } | ForEach-Object { " ^
    "        Copy-Item $_.FullName -Destination $DriverFolder -Force -ErrorAction SilentlyContinue; " ^
    "    }; " ^
    "} " ^
    "Write-Host 'Installing downloaded driver updates...' -ForegroundColor Green; " ^
    "Install-WindowsUpdate -Category 'Drivers' -AcceptAll -AutoReboot"

echo.
echo ========================================================
echo Process completed.
echo ========================================================
pause