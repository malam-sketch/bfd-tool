@echo off
setlocal
cd /d "%~dp0"
echo.
echo  Starting BFD Tool deploy...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0deploy.ps1"
if errorlevel 1 (
  echo.
  echo  The deploy failed. Scroll up to see the error.
  echo.
  pause
)
endlocal
