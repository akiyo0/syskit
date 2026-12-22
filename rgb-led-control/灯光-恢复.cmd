@echo off
rem Turn GPU / motherboard LEDs back on and start the FROST effect
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rgb-led.ps1" frost %*
echo.
pause
