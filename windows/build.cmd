@echo off
chcp 65001 >nul
rem MTP 탐색기 (Windows) 빌드: .NET 10 SDK 필요 — https://dotnet.microsoft.com/download
rem 결과: windows\publish\win-x64\MTPExplorer.exe (단일 파일, .NET 설치 없이 실행)
cd /d "%~dp0"
dotnet publish MtpExplorer\MtpExplorer.csproj -c Release -r win-x64 --self-contained true ^
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true ^
  -o publish\win-x64
if errorlevel 1 pause & exit /b 1
echo.
echo 완료: %~dp0publish\win-x64\MTPExplorer.exe
pause
