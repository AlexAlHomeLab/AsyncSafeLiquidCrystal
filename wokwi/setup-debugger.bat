@echo off
setlocal
cd /d "%~dp0"

if exist "tools\avr-gdb\avr-gdb.exe" (
    echo avr-gdb already installed.
    tools\avr-gdb\avr-gdb.exe --version | findstr /C:"GNU gdb"
    exit /b 0
)

echo.
echo Installing avr-gdb 16.3 for Wokwi debugging...
echo PlatformIO avr-gdb 7.8 is too old and will fail with Wokwi.
echo Source: https://github.com/ZakKemble/avr-gcc-build/releases
echo.

set "URL=https://github.com/ZakKemble/avr-gcc-build/releases/download/v15.2.0-1/avr-gcc-15.2.0-x64-windows.zip"
set "ZIP=%TEMP%\avr-gcc-wokwi.zip"
set "EXTRACT=%TEMP%\avr-gcc-wokwi-extract"

if not exist "tools\avr-gdb" mkdir "tools\avr-gdb"

echo Downloading ~155 MB...
powershell -NoProfile -Command ^
  "$ProgressPreference='SilentlyContinue';" ^
  "Invoke-WebRequest -Uri '%URL%' -OutFile '%ZIP%';" ^
  "if (-not $?) { exit 1 }"

if %ERRORLEVEL% NEQ 0 (
    echo Download failed.
    exit /b 1
)

if exist "%EXTRACT%" rmdir /s /q "%EXTRACT%"
mkdir "%EXTRACT%"

echo Extracting avr-gdb.exe...
powershell -NoProfile -Command ^
  "Expand-Archive -Path '%ZIP%' -DestinationPath '%EXTRACT%' -Force;" ^
  "$dir = Get-ChildItem '%EXTRACT%' -Directory | Select-Object -First 1;" ^
  "Copy-Item (Join-Path $dir.FullName 'bin\avr-gdb.exe') 'tools\avr-gdb\avr-gdb.exe' -Force"

if %ERRORLEVEL% NEQ 0 (
    echo Extract failed.
    exit /b 1
)

del "%ZIP%" 2>nul
rmdir /s /q "%EXTRACT%" 2>nul

echo.
echo OK: tools\avr-gdb\avr-gdb.exe
tools\avr-gdb\avr-gdb.exe --version | findstr /C:"GNU gdb"
