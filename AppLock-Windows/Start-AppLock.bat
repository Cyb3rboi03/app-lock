@echo off
setlocal EnableExtensions
set "EXE=%LOCALAPPDATA%\AppLockWindows\Bin\AppLockWindows.exe"
if not exist "%EXE%" (
  call "%~dp0Install-AppLock.bat"
  exit /b %ERRORLEVEL%
)
start "" "%EXE%" %*
exit /b 0
