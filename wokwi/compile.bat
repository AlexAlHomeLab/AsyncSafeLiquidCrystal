@echo off
cd /d "%~dp0"
echo Compiling debug firmware for Arduino Mega 2560...
pio run -e megaatmega2560_debug
if %ERRORLEVEL% NEQ 0 exit /b %ERRORLEVEL%
echo.
echo OK: build\megaatmega2560_debug\firmware.hex
echo     build\megaatmega2560_debug\firmware.elf
