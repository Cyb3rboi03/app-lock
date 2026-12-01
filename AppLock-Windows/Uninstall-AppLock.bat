@echo off
setlocal EnableExtensions
title Uninstall AppLock for Windows

echo Stopping AppLockWindows...
taskkill /F /IM AppLockWindows.exe >nul 2>nul

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) 'AppLock.lnk') -Force -ErrorAction SilentlyContinue; " ^
  "Remove-Item (Join-Path ([Environment]::GetFolderPath('Programs')) 'AppLock.lnk') -Force -ErrorAction SilentlyContinue; " ^
  "Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) 'AppLock.lnk') -Force -ErrorAction SilentlyContinue"

if exist "%LOCALAPPDATA%\AppLockWindows\Bin" rmdir /s /q "%LOCALAPPDATA%\AppLockWindows\Bin"

echo.
echo AppLock shortcuts and binaries have been removed.
echo Your encrypted vault in %LOCALAPPDATA%\AppLockWindows\Vault was kept safe.
pause
exit /b 0
