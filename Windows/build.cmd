@echo off
chcp 65001 >nul
cd /d "%~dp0"
taskkill /im MTPBrowser.exe /f >nul 2>&1
echo === MTP Explorer build %date% %time% === > build.log
dotnet --list-sdks >> build.log 2>&1
dotnet publish MTPBrowser.Windows.csproj -c Release -r win-x64 -p:Platform=x64 -o publish -nologo -clp:NoSummary >> build.log 2>&1
set RC=%ERRORLEVEL%
echo EXIT=%RC% >> build.log
if not "%RC%"=="0" exit /b %RC%
set MTP_LOG=%~dp0debug.log
start "" "%~dp0publish\MTPBrowser.exe"
exit /b 0
