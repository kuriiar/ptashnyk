@echo off
rem Ptashnyk USB: runs make-usb.ps1 from the same folder; all parameters are passed through.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0make-usb.ps1" %*
exit /b %errorlevel%
