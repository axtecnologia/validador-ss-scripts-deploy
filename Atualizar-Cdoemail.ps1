param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string] $tipo,

    [Parameter(Mandatory = $true, Position = 1)]
    [string] $valor,

    [Parameter(Mandatory = $true, Position = 2)]
    [ValidateNotNullOrEmpty()]
    [string] $diretorioDestino
)

$ErrorActionPreference = 'Stop'
$valor = $valor.Trim().ToLowerInvariant()
$tipo = $tipo.Trim()
if ($valor -notin @('original', 'modificado')) {
    throw "valor invalido: use 'original' ou 'modificado'."
}
if (-not $tipo) {
    throw 'tipo nao pode ser vazio.'
}

# Os diretórios cdoemail, temp e o config.json ficam um nível acima deste script.
$raiz = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$pastaCdoemail = Join-Path $raiz 'cdoemail'
$pastaTemp = Join-Path $raiz 'temp'
$arquivoConfig = Join-Path $raiz 'config.json'
$nomeOrigem = "cdoemail_$valor.apl"
$arquivoOrigem = Join-Path $pastaCdoemail $nomeOrigem
$arquivoTemp = Join-Path $pastaTemp 'cdoemail.apl'
$destino = [System.IO.Path]::GetFullPath((Join-Path $diretorioDestino 'cdoemail.apl'))

if (-not (Test-Path -LiteralPath $arquivoOrigem -PathType Leaf)) {
    throw "arquivo de origem nao encontrado: $arquivoOrigem"
}
if (-not (Test-Path -LiteralPath $arquivoConfig -PathType Leaf)) {
    throw "config.json nao encontrado: $arquivoConfig"
}
if (-not (Test-Path -LiteralPath $diretorioDestino -PathType Container)) {
    throw "diretorio destino nao encontrado: $diretorioDestino"
}
if (-not (Test-Path -LiteralPath $pastaTemp -PathType Container)) {
    New-Item -ItemType Directory -Path $pastaTemp -Force | Out-Null
}

# Prepara o arquivo escolhido com o nome padrao antes de substituir o destino.
Copy-Item -LiteralPath $arquivoOrigem -Destination $arquivoTemp -Force

try {
    Move-Item -LiteralPath $arquivoTemp -Destination $destino -Force
    if (-not (Test-Path -LiteralPath $destino -PathType Leaf) -or (Test-Path -LiteralPath $arquivoTemp)) {
        throw 'a movimentacao nao confirmou a substituicao do arquivo destino.'
    }
} catch {
    # Plano alternativo para destinos em que Move-Item nao consegue sobrescrever.
    if (Test-Path -LiteralPath $destino) {
        Remove-Item -LiteralPath $destino -Force
    }
    Copy-Item -LiteralPath $arquivoTemp -Destination $destino -Force
    if (-not (Test-Path -LiteralPath $destino -PathType Leaf)) {
        throw "nao foi possivel substituir o arquivo destino: $destino"
    }
    Remove-Item -LiteralPath $arquivoTemp -Force
}

# A configuracao so e atualizada depois de confirmar a substituicao.
$configTexto = [System.IO.File]::ReadAllText($arquivoConfig)
$config = ConvertFrom-Json -InputObject $configTexto
if ($null -eq $config -or $null -eq $config.PSObject.Properties[$tipo]) {
    throw "o atributo '$tipo' nao existe no config.json."
}
$config.PSObject.Properties[$tipo].Value = $valor
$configAtualizado = ConvertTo-Json -InputObject $config -Depth 100
$configTemporario = $arquivoConfig + '.tmp'
try {
    [System.IO.File]::WriteAllText($configTemporario, $configAtualizado, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $configTemporario -Destination $arquivoConfig -Force
} finally {
    if (Test-Path -LiteralPath $configTemporario) {
        Remove-Item -LiteralPath $configTemporario -Force
    }
}

Write-Output "arquivo substituido: $destino"
Write-Output "config.json atualizado: $tipo=$valor"
