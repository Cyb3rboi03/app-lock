@echo off
setlocal EnableExtensions
title AppLock for Windows - Installer

set "PKG_DIR=%~dp0"
set "INSTALL_DIR=%LOCALAPPDATA%\AppLockWindows\Bin"
set "OUT_EXE=%INSTALL_DIR%\AppLockWindows.exe"

echo.
echo ==================================================
echo   Installing AppLock for Windows 10 / 11
echo ==================================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -Path '%PKG_DIR%' -Recurse -File | Unblock-File -ErrorAction SilentlyContinue" >nul 2>nul

set "CSC=%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" (
  set "CSC=%SystemRoot%\Microsoft.NET\Framework\v4.0.30319\csc.exe"
)
if not exist "%CSC%" (
  echo ERROR: Microsoft .NET Framework 4.x compiler (csc.exe^) was not found.
  echo Please enable .NET Framework 4.8 in Windows Features and try again.
  pause
  exit /b 1
)

taskkill /F /IM AppLockWindows.exe >nul 2>nul
if not exist "%INSTALL_DIR%" mkdir "%INSTALL_DIR%"

echo Compiling optimized native AppLockWindows.exe ...
"%CSC%" /nologo /optimize+ /target:winexe /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Security.dll /r:System.Web.Extensions.dll /out:"%OUT_EXE%" "%PKG_DIR%src\*.cs"

if errorlevel 1 (
  echo.
  echo Build failed. Please review any compiler message above.
  pause
  exit /b 1
)

echo Creating Desktop, Start Menu, and Auto-Start shortcuts...
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$ws = New-Object -ComObject WScript.Shell; " ^
  "$desk = [Environment]::GetFolderPath('Desktop'); " ^
  "$s1 = $ws.CreateShortcut((Join-Path $desk 'AppLock.lnk')); " ^
  "$s1.TargetPath = '%OUT_EXE%'; $s1.WorkingDirectory = '%INSTALL_DIR%'; $s1.Description = 'AppLock for Windows'; $s1.Save(); " ^
  "$prog = Join-Path ([Environment]::GetFolderPath('Programs')) 'AppLock.lnk'; " ^
  "$s2 = $ws.CreateShortcut($prog); " ^
  "$s2.TargetPath = '%OUT_EXE%'; $s2.WorkingDirectory = '%INSTALL_DIR%'; $s2.Description = 'AppLock for Windows'; $s2.Save(); " ^
  "$startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'AppLock.lnk'; " ^
  "$s3 = $ws.CreateShortcut($startup); " ^
  "$s3.TargetPath = '%OUT_EXE%'; $s3.Arguments = '--background'; $s3.WorkingDirectory = '%INSTALL_DIR%'; $s3.Save()"

echo.
echo AppLock installed successfully! Launching now...
start "" "%OUT_EXE%"
exit /b 0
