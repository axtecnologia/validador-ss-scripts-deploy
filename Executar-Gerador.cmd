@echo off
setlocal
cd /d "%~dp0"
set /p "banco_dados=informe o nome do banco de dados: "
set /p "ambiente=informe o ambiente (desenvolvimento, homologacao ou producao): "
powershell.exe -NoLogo -File "%~dp0Gerar-Validacao.ps1" -pastaScripts "%~dp0" -bancoDados "%banco_dados%" -ambiente "%ambiente%"
echo.
echo codigo de saida do powershell: %ERRORLEVEL%
echo.
pause
endlocal

