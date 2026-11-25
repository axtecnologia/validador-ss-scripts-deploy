$ErrorActionPreference = 'Stop'
$root = (Get-Location).Path
$outputName = 'ValidarSintaxe_Gerado.sql'
$outputPath = Join-Path $root $outputName
$files = @(Get-ChildItem -LiteralPath $root -Filter '*.sql' -File |
    Where-Object { $_.Name -ne $outputName } |
    Sort-Object Name)

if ($files.Count -eq 0) { throw "Nenhum arquivo .sql encontrado na pasta atual: $root" }

$builder = New-Object System.Text.StringBuilder
[void]$builder.AppendLine('-- Gerado para análise sintática pelo SQL Server. Nenhum script será executado.')
[void]$builder.AppendLine('-- Execute em uma aba descartável do SSMS; feche a aba ao terminar.')
[void]$builder.AppendLine('SET PARSEONLY ON;')
[void]$builder.AppendLine('GO')

foreach ($file in $files) {
    [void]$builder.AppendLine('')
    [void]$builder.AppendLine('-- INICIO: ' + $file.Name.Replace('--', '- -'))
    $reader = New-Object System.IO.StreamReader($file.FullName, $true)
    try { $contents = $reader.ReadToEnd() } finally { $reader.Dispose() }
    [void]$builder.AppendLine($contents)
    [void]$builder.AppendLine('GO')
    [void]$builder.AppendLine('-- FIM: ' + $file.Name.Replace('--', '- -'))
}

[System.IO.File]::WriteAllText($outputPath, $builder.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Output "Scripts incluídos em ordem alfabética: $($files.Count)"
Write-Output "Arquivo gerado: $outputPath"
