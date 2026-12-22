@echo off
rem Turn GPU / motherboard LEDs OFF (brightness 0%%)
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rgb-led.ps1" off %*
echo.
pause
