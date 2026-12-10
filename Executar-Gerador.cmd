@echo off
setlocal
cd /d "%~dp0"
set /p "banco_dados=informe o nome do banco de dados: "
powershell.exe -NoLogo -File "%~dp0Gerar-Validacao.ps1" -pastaScripts "%~dp0" -bancoDados "%banco_dados%"
echo.
echo codigo de saida do powershell: %ERRORLEVEL%
echo.
pause
endlocal

