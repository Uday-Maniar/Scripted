@echo off
TITLE Backup Drivers
echo Creating driver backup at D:\Drivers Backup...
powershell -Command "Export-WindowsDriver -Online -Destination 'D:\Drivers Backup'"
echo.
echo Backup completed successfully!
pause