param(
    [Parameter(Mandatory = $true)] [string] $PastaScripts,
    [string] $Relatorio = ".\relatorio-sintaxe.json",
    [string] $ScriptDomPath
)

$ErrorActionPreference = 'Stop'

function Find-ScriptDom {
    param([string] $ExplicitPath)

    if ($ExplicitPath) {
        if (-not (Test-Path -LiteralPath $ExplicitPath -PathType Leaf)) {
            throw "ScriptDom não encontrado no caminho informado: $ExplicitPath"
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }

    $roots = @(
        (Join-Path $env:ProgramFiles 'Microsoft SQL Server'),
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft SQL Server'),
        (Join-Path $env:ProgramFiles 'Microsoft SQL Server Management Studio'),
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft SQL Server Management Studio')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) }

    foreach ($root in $roots) {
        $candidate = Get-ChildItem -LiteralPath $root -Filter 'Microsoft.SqlServer.TransactSql.ScriptDom.dll' -File -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($candidate) { return $candidate.FullName }
    }
    return $null
}

$scriptRoot = (Resolve-Path -LiteralPath $PastaScripts).Path
$dllPath = Find-ScriptDom -ExplicitPath $ScriptDomPath
if (-not $dllPath) {
    throw @'
Não encontrei Microsoft.SqlServer.TransactSql.ScriptDom.dll. Instale/identifique os componentes de gerenciamento do SQL Server ou informe o caminho da DLL com -ScriptDomPath. A ferramenta não baixa dependências nem acessa a rede.
'@
}

Add-Type -Path $dllPath
$parser = New-Object Microsoft.SqlServer.TransactSql.ScriptDom.TSql150Parser($true)
$files = @(Get-ChildItem -LiteralPath $scriptRoot -Filter '*.sql' -File -Recurse | Sort-Object FullName)
if ($files.Count -eq 0) { throw "Nenhum arquivo .sql encontrado em $scriptRoot" }

$results = foreach ($file in $files) {
    $parseErrors = $null
    $reader = New-Object System.IO.StreamReader($file.FullName, $true)
    try {
        $null = $parser.Parse($reader, [ref]$parseErrors)
    }
    finally {
        $reader.Dispose()
    }

    $issues = @(
        foreach ($parseError in $parseErrors) {
            [pscustomobject]@{
                line = [int]$parseError.Line
                column = [int]$parseError.Column
                number = [int]$parseError.Number
                message = [string]$parseError.Message
            }
        }
    )

    [pscustomobject]@{
        file = $file.FullName.Substring($scriptRoot.Length).TrimStart('\')
        status = if ($issues.Count -eq 0) { 'sintaxe_aprovada' } else { 'erro_de_sintaxe' }
        errors = $issues
    }
}

$document = [pscustomobject]@{
    formatVersion = 1
    checkedAtUtc = [DateTime]::UtcNow.ToString('o')
    parser = 'ScriptDom TSql150Parser (SQL Server 2019)'
    scriptDomPath = $dllPath
    scope = 'Somente análise sintática. Não valida existência de objetos/colunas e não executa SQL.'
    files = @($results)
}

$fullReport = [System.IO.Path]::GetFullPath($Relatorio)
$reportParent = [System.IO.Path]::GetDirectoryName($fullReport)
if (-not [System.IO.Directory]::Exists($reportParent)) {
    [System.IO.Directory]::CreateDirectory($reportParent) | Out-Null
}
$document | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $fullReport -Encoding UTF8

$errorCount = @($results | Where-Object { $_.status -ne 'sintaxe_aprovada' }).Count
Write-Output "Arquivos analisados: $($files.Count)"
Write-Output "Arquivos com erro sintático: $errorCount"
Write-Output "Relatório: $fullReport"
