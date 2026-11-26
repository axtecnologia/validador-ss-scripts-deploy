@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -File "%~dp0Gerar-Validacao.ps1"
echo.
echo PowerShell exit code: %ERRORLEVEL%
echo.
pause
endlocal
