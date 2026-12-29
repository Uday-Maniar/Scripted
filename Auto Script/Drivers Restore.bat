@echo off
TITLE Restore Drivers
echo Restoring drivers from D:\Drivers Backup...
pnputil /add-driver "D:\Drivers Backup\*.inf" /subdirs /install
echo.
echo Driver restoration process finished!
pause