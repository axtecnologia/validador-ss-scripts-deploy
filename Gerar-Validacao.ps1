param(
    [Parameter(Position = 0)] [string] $pastaScripts = $PSScriptRoot,
    [Parameter(Position = 1)] [string] $bancoDados,
    [Parameter(Position = 2)] [string] $ambiente
)

$ErrorActionPreference = 'Stop'
if (-not $bancoDados) { $bancoDados = Read-Host 'informe o nome do banco de dados' }
if (-not $bancoDados.Trim()) { throw 'o nome do banco de dados e obrigatorio.' }
if (-not $ambiente) { $ambiente = Read-Host 'informe o ambiente: desenvolvimento, homologacao ou producao' }
$ambiente = $ambiente.Trim()
$ambienteNormalizado = $ambiente.Normalize([System.Text.NormalizationForm]::FormD)
$ambienteNormalizado = [regex]::Replace($ambienteNormalizado, '\p{Mn}', '').ToLowerInvariant()
switch ($ambienteNormalizado) {
    'desenvolvimento' { $pastaAmbiente = 'desenv' }
    'homologacao' { $pastaAmbiente = 'homolog' }
    'producao' { $pastaAmbiente = 'prod' }
    default { throw 'ambiente invalido. use desenvolvimento, homologacao ou producao.' }
}
$root = (Resolve-Path -LiteralPath $pastaScripts).Path
$outputName = '999_auto_checkGMUD.sql'
$outputPath = [System.IO.Path]::GetFullPath((Join-Path $root $outputName))
$files = @(Get-ChildItem -LiteralPath $root -Filter '*.sql' -File |
    Where-Object { [System.IO.Path]::GetFullPath($_.FullName) -ne $outputPath } |
    Sort-Object Name)
if ($files.Count -eq 0) { throw "nenhum arquivo .sql encontrado em: $root" }

$identifier = '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[A-Za-z_#@][\w$#@]*)'
$objectName = "$identifier(?:\s*\.\s*$identifier){0,2}"
$rows = New-Object System.Collections.Generic.List[object]
$manual = New-Object System.Collections.Generic.List[object]
$rollbackObjects = New-Object System.Collections.Generic.List[object]
$rowKeys = @{}
$manualKeys = @{}
$rollbackKeys = @{}

function Sql-Literal([string] $value) { "N'" + $value.Replace("'", "''") + "'" }
function Identifier-Value([string] $value) {
    $value = $value.Trim()
    if ($value.StartsWith('[') -and $value.EndsWith(']')) { return $value.Substring(1, $value.Length - 2).Replace(']]', ']') }
    if ($value.StartsWith('"') -and $value.EndsWith('"')) { return $value.Substring(1, $value.Length - 2).Replace('""', '"') }
    return $value
}
function Parse-Name([string] $value) {
    $parts = @([regex]::Matches($value, $script:identifier) | ForEach-Object { Identifier-Value $_.Value })
    if ($parts.Count -eq 1) { return [pscustomobject]@{ Schema='dbo'; Name=$parts[0]; Valid=($parts[0] -notmatch '^[@#]') } }
    if ($parts.Count -eq 2) { return [pscustomobject]@{ Schema=$parts[0]; Name=$parts[1]; Valid=$true } }
    return [pscustomobject]@{ Schema=''; Name=$value.Trim(); Valid=$false }
}
function Blank-Sql([string] $text) {
    $text = [regex]::Replace($text, '(?s)/\*.*?\*/', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
    $text = [regex]::Replace($text, '(?m)--[^\r\n]*', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
    return [regex]::Replace($text, "'(?:''|[^'])*'", { param($m) ($m.Value -replace '[^\r\n]', ' ') })
}
function Line-At([string] $text, [int] $index) { return ($text.Substring(0, [Math]::Max(0, $index)).Split("`n")).Count }
function Add-Row([string] $type, [string] $schema, [string] $name, [string] $parentSchema, [string] $parentName, [string] $column, [string] $file, [int] $line) {
    $key = (@($type,$schema,$name,$parentSchema,$parentName,$column) -join '|').ToLowerInvariant()
    if (-not $script:rowKeys.ContainsKey($key)) {
        $script:rowKeys[$key] = $true
        $script:rows.Add([pscustomobject]@{ Type=$type; Schema=$schema; Name=$name; ParentSchema=$parentSchema; ParentName=$parentName; Column=$column; File=$file; Line=$line })
    }
}
function Add-Manual([string] $file, [int] $line, [string] $reason) {
    $key = ($file + '|' + $line + '|' + $reason).ToLowerInvariant()
    if (-not $script:manualKeys.ContainsKey($key)) {
        $script:manualKeys[$key] = $true
        $script:manual.Add([pscustomobject]@{ File=$file; Line=$line; Reason=$reason })
    }
}
function Add-RollbackObject([string] $type, [string] $schema, [string] $name, [string] $parentSchema, [string] $parentName, [string] $column, [string] $file, [int] $line) {
    $key = (@($type,$schema,$name,$parentSchema,$parentName,$column) -join '|').ToLowerInvariant()
    if (-not $script:rollbackKeys.ContainsKey($key)) {
        $script:rollbackKeys[$key] = $true
        $script:rollbackObjects.Add([pscustomobject]@{ Type=$type; Schema=$schema; Name=$name; ParentSchema=$parentSchema; ParentName=$parentName; Column=$column; File=$file; Line=$line })
    }
}
function Quote-SqlIdentifier([string] $value) { '[' + $value.Replace(']', ']]') + ']' }
function Read-BalancedContent([string] $text, [int] $openIndex) {
    if ($openIndex -lt 0 -or $openIndex -ge $text.Length -or $text[$openIndex] -ne '(') { return [pscustomobject]@{ Parsed=$false; Content=''; End=$openIndex } }
    $depth = 0; $start = $openIndex + 1
    for ($i = $openIndex; $i -lt $text.Length; $i++) {
        if ($text[$i] -eq '(') { $depth++ }
        elseif ($text[$i] -eq ')') {
            $depth--
            if ($depth -eq 0) { return [pscustomobject]@{ Parsed=$true; Content=$text.Substring($start, $i - $start); End=$i } }
        }
    }
    return [pscustomobject]@{ Parsed=$false; Content=''; End=$text.Length }
}
function Split-TopLevel([string] $text) {
    $items = New-Object System.Collections.Generic.List[string]
    $depth = 0; $start = 0
    for ($i = 0; $i -lt $text.Length; $i++) {
        if ($text[$i] -eq '(') { $depth++ }
        elseif ($text[$i] -eq ')') { $depth-- }
        elseif ($text[$i] -eq ',' -and $depth -eq 0) { $items.Add($text.Substring($start, $i - $start)); $start = $i + 1 }
    }
    if ($start -lt $text.Length) { $items.Add($text.Substring($start)) }
    return @($items)
}
function Get-ColumnNames([string] $definitions) {
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($definition in (Split-TopLevel $definitions)) {
        if ($definition.Trim() -match ('^(?<name>' + $script:identifier + ')\s+')) {
            $columnName = Identifier-Value $Matches.name
            if ($columnName -notmatch '^(?i:CONSTRAINT|PRIMARY|FOREIGN|UNIQUE|CHECK|INDEX)$') { $names.Add($columnName) }
        }
    }
    return @($names)
}
function Get-TopLevelKeyword([string] $text, [int] $start, [string] $keyword) {
    $depth = 0
    for ($i = $start; $i -lt $text.Length; $i++) {
        if ($text[$i] -eq '(') { $depth++ }
        elseif ($text[$i] -eq ')') { $depth-- }
        elseif ($depth -eq 0 -and $i + $keyword.Length -le $text.Length -and [string]::Compare($text, $i, $keyword, 0, $keyword.Length, $true) -eq 0) {
            $before = if ($i -eq 0) { ' ' } else { [string]$text[$i - 1] }
            $after = if ($i + $keyword.Length -ge $text.Length) { ' ' } else { [string]$text[$i + $keyword.Length] }
            if ($before -notmatch '[\w$#]' -and $after -notmatch '[\w$#]') { return $i }
        }
    }
    return -1
}
function Get-ViewColumns([string] $body, [int] $start) {
    $selectIndex = Get-TopLevelKeyword $body $start 'SELECT'
    if ($selectIndex -lt 0) { return [pscustomobject]@{ Parsed=$false; Columns=@() } }
    $projectionStart = $selectIndex + 6
    $projectionTail = $body.Substring($projectionStart)
    if ($projectionTail -match '^\s*(?:DISTINCT|ALL)\b') { $projectionStart += $Matches[0].Length }
    $fromIndex = Get-TopLevelKeyword $body $projectionStart 'FROM'
    if ($fromIndex -lt 0) { return [pscustomobject]@{ Parsed=$false; Columns=@() } }
    $projection = $body.Substring($projectionStart, $fromIndex - $projectionStart).Trim()
    $columns = New-Object System.Collections.Generic.List[string]
    foreach ($expression in (Split-TopLevel $projection)) {
        $expr = $expression.Trim()
        if (-not $expr -or $expr -match '(^|\.)\*($|\s)') { return [pscustomobject]@{ Parsed=$false; Columns=@() } }
        if ($expr -match ('(?is)\bAS\s+(?<alias>' + $script:identifier + ')\s*$')) {
            $columns.Add((Identifier-Value $Matches.alias)); continue
        }
        if ($expr -match ('(?is)^(?<base>' + $script:identifier + '(?:\s*\.\s*' + $script:identifier + ')*)\s+(?<alias>' + $script:identifier + ')\s*$')) {
            $columns.Add((Identifier-Value $Matches.alias)); continue
        }
        if ($expr -match ('^(?<name>' + $script:identifier + '(?:\s*\.\s*' + $script:identifier + ')*)$')) {
            $last = @([regex]::Matches($Matches.name, $script:identifier)) | Select-Object -Last 1
            $columns.Add((Identifier-Value $last.Value)); continue
        }
        return [pscustomobject]@{ Parsed=$false; Columns=@() }
    }
    return [pscustomobject]@{ Parsed=$true; Columns=@($columns) }
}

for ($fileIndex = 0; $fileIndex -lt $files.Count; $fileIndex++) {
    $file = $files[$fileIndex]
    $reader = New-Object System.IO.StreamReader($file.FullName, $true)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $code = Blank-Sql $raw

    $createPattern = '(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?(?<kind>TABLE|VIEW|TRIGGER|SEQUENCE|PROCEDURE|PROC|FUNCTION|SYNONYM)\s+(?<obj>' + $objectName + ')'
    foreach ($match in [regex]::Matches($code, $createPattern)) {
        $obj = Parse-Name $match.Groups['obj'].Value
        $line = Line-At $code $match.Index
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'formato do nome alvo de create nao reconhecido.'; continue }
        $kind = $match.Groups['kind'].Value.ToUpperInvariant()
        $type = switch ($kind) {
            'TABLE' { 'tabela' }
            'VIEW' { 'view' }
            'TRIGGER' { 'trigger' }
            'SEQUENCE' { 'sequence' }
            { $_ -in 'PROCEDURE','PROC' } { 'procedure' }
            'FUNCTION' { 'funcao' }
            'SYNONYM' { 'sinonimo' }
        }
        if ($type) { Add-RollbackObject $type $obj.Schema $obj.Name '' '' '' $file.Name $line }
        $parentSchema = ''; $parentName = ''
        if ($kind -eq 'TRIGGER') {
            $afterName = $code.Substring([Math]::Min($code.Length, $match.Index + $match.Length))
            if ($afterName -match '(?is)^\s*ON\s+(?:DATABASE|ALL\s+SERVER)\b') {
                Add-Manual $file.Name $line 'trigger de banco/servidor precisa de revisao manual no catalogo.'
                Add-Row 'trigger_ddl' '' $obj.Name '' '' '' $file.Name $line
                continue
            }
            if ($afterName -match ('(?is)^\s*ON\s+(?<parent>' + $objectName + ')')) {
                $parent = Parse-Name $Matches.parent
                if ($parent.Valid) { $parentSchema = $parent.Schema; $parentName = $parent.Name }
                else { Add-Manual $file.Name $line 'objeto pai do trigger nao foi reconhecido.' }
            }
        }
        Add-Row $type $obj.Schema $obj.Name $parentSchema $parentName '' $file.Name $line

        if ($kind -eq 'TABLE') {
            $openIndex = $code.IndexOf('(', $match.Index + $match.Length)
            $body = Read-BalancedContent $code $openIndex
            if ($body.Parsed) {
                foreach ($column in (Get-ColumnNames $body.Content)) {
                    Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
                }
            } else { Add-Manual $file.Name $line 'colunas do create table nao puderam ser interpretadas.' }
        }

        if ($kind -eq 'VIEW') {
            $tailStart = $match.Index + $match.Length
            $tail = $code.Substring($tailStart)
            $explicitColumns = $null
            if ($tail -match ('(?is)^\s*\((?<list>[^)]*)\)\s*AS\b')) {
                $explicitColumns = Get-ColumnNames $Matches.list
            } else {
                $asMatch = [regex]::Match($tail, '(?i)\bAS\b')
                if ($asMatch.Success) {
                    $viewCols = Get-ViewColumns $tail ($asMatch.Index + 2)
                    if ($viewCols.Parsed) { $explicitColumns = $viewCols.Columns }
                }
            }
            if ($null -ne $explicitColumns) {
                foreach ($column in $explicitColumns) { Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line }
            } else { Add-Manual $file.Name $line 'colunas de saida da view nao puderam ser identificadas com seguranca.' }
        }
    }

    $alterObjectPattern = '(?i)\bALTER\s+(?<kind>TABLE|VIEW|TRIGGER|SEQUENCE|PROCEDURE|PROC|FUNCTION)\s+(?<obj>' + $objectName + ')'
    foreach ($match in [regex]::Matches($code, $alterObjectPattern)) {
        $obj = Parse-Name $match.Groups['obj'].Value
        $line = Line-At $code $match.Index
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'formato do nome alvo de alter nao reconhecido.'; continue }
        $kind = $match.Groups['kind'].Value.ToUpperInvariant()
        $type = switch ($kind) {
            'TABLE' { 'tabela' }
            'VIEW' { 'view' }
            'TRIGGER' { 'trigger' }
            'SEQUENCE' { 'sequence' }
            { $_ -in 'PROCEDURE','PROC' } { 'procedure' }
            'FUNCTION' { 'funcao' }
        }
        if ($kind -eq 'TRIGGER') {
            $alterTail = $code.Substring([Math]::Min($code.Length, $match.Index + $match.Length))
            if ($alterTail -match '(?is)^\s*ON\s+(?:DATABASE|ALL\s+SERVER)\b') {
                Add-Manual $file.Name $line 'trigger de banco/servidor precisa de revisao manual no catalogo.'
                Add-Row 'trigger_ddl' '' $obj.Name '' '' '' $file.Name $line
                continue
            }
        }
        Add-Row $type $obj.Schema $obj.Name '' '' '' $file.Name $line
        if ($kind -eq 'TABLE') {
            $tailStart = $match.Index + $match.Length
            $tail = $code.Substring($tailStart)
            if ($tail -match ('(?ims)^\s+ADD\s+(?<defs>.*?)(?=;|^\s*GO\b|^\s*(?:ALTER|CREATE|DROP|INSERT|UPDATE|DELETE|SELECT|EXEC)\b|\z)')) {
                $definitions = $Matches.defs
                foreach ($definition in (Split-TopLevel $definitions)) {
                    if ($definition.Trim() -match ('(?is)^CONSTRAINT\s+(?<constraint>' + $identifier + ')')) {
                        $constraintName = Identifier-Value $Matches.constraint
                        Add-RollbackObject 'constraint' $obj.Schema $constraintName $obj.Schema $obj.Name '' $file.Name $line
                    } elseif ($definition.Trim() -match '(?is)^(?:PRIMARY\s+KEY|FOREIGN\s+KEY|UNIQUE|CHECK)\b') {
                        Add-Manual $file.Name $line 'constraint sem nome explicito em alter table; o nome gerado pelo SQL Server nao pode ser identificado com seguranca.'
                    }
                }
                foreach ($column in (Get-ColumnNames $definitions)) {
                    Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
                    Add-RollbackObject 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
                }
            } elseif ($tail -match ('(?is)^\s+ALTER\s+COLUMN\s+(?<column>' + $identifier + ')\s+')) {
                $column = Identifier-Value $Matches.column
                Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
                Add-Manual $file.Name $line 'alter column modifica dados ou definicao existente; rollback automatico nao consegue restaurar o estado anterior.'
            } elseif ($tail -match '(?is)^\s+DROP\s+COLUMN\b') {
                Add-Manual $file.Name $line 'drop column nao e verificado como coluna existente no catalogo.'
            } else { Add-Manual $file.Name $line 'alter table identificado; revisar manualmente colunas ou restricoes alteradas.' }
        }
        if ($kind -eq 'VIEW') {
            $tail = $code.Substring($match.Index + $match.Length)
            $asMatch = [regex]::Match($tail, '(?i)\bAS\b')
            if ($asMatch.Success) {
                $viewCols = Get-ViewColumns $tail ($asMatch.Index + 2)
                if ($viewCols.Parsed) {
                    foreach ($column in $viewCols.Columns) { Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line }
                } else { Add-Manual $file.Name $line 'colunas de saida do alter view nao puderam ser identificadas com seguranca.' }
            }
        }
    }

    $indexPattern = '(?i)\bCREATE\s+(?:UNIQUE\s+)?(?:(?:CLUSTERED|NONCLUSTERED)(?:\s+COLUMNSTORE)?|XML|SPATIAL)?\s*INDEX\s+(?<index>' + $identifier + ')\s+ON\s+(?<table>' + $objectName + ')'
    foreach ($match in [regex]::Matches($code, $indexPattern)) {
        $indexName = Identifier-Value $match.Groups['index'].Value
        $table = Parse-Name $match.Groups['table'].Value
        $line = Line-At $code $match.Index
        if ($table.Valid) {
            Add-RollbackObject 'indice' $table.Schema $indexName $table.Schema $table.Name '' $file.Name $line
        } else {
            Add-Manual $file.Name $line 'nome da tabela do create index nao foi reconhecido para o rollback.'
        }
    }

    # o nome do sinonimo e verificado; destinos remotos ou externos ficam para revisao manual.
    if ($code -match '(?i)\bCREATE\s+SYNONYM\b') {
        if ($code -match '(?i)\bCREATE\s+SYNONYM\b[^;]+\bFOR\s+[^\s;]+\.[^\s;]+\.[^\s;]+\.[^\s;]+') {
            Add-Manual $file.Name 1 'o destino do sinonimo e remoto ou tem quatro partes; revisar manualmente.'
        }
    }
}

$sql = New-Object System.Text.StringBuilder
$databaseQuoted = '[' + $bancoDados.Replace(']', ']]') + ']'
[void]$sql.AppendLine('use ' + $databaseQuoted)
[void]$sql.AppendLine('go')
[void]$sql.AppendLine('-- gerado apos aplicar os arquivos sql; consulta somente os metadados do catalogo.')
[void]$sql.AppendLine('declare @objetos table')
[void]$sql.AppendLine('(')
[void]$sql.AppendLine('    tipoObjeto varchar(20) not null,')
[void]$sql.AppendLine('    schemaObjeto sysname not null,')
[void]$sql.AppendLine('    nomeObjeto sysname not null,')
[void]$sql.AppendLine('    schemaPai sysname null,')
[void]$sql.AppendLine('    objetoPai sysname null,')
[void]$sql.AppendLine('    nomeColuna sysname null,')
[void]$sql.AppendLine('    arquivo nvarchar(260) not null,')
[void]$sql.AppendLine('    linha int not null')
[void]$sql.AppendLine(');')
[void]$sql.AppendLine('')
foreach ($row in $rows) {
    $parentSchema = if ($row.ParentSchema) { Sql-Literal $row.ParentSchema } else { 'NULL' }
    $parentName = if ($row.ParentName) { Sql-Literal $row.ParentName } else { 'NULL' }
    $column = if ($row.Column) { Sql-Literal $row.Column } else { 'NULL' }
    $values = (Sql-Literal $row.Type) + ', ' + (Sql-Literal $row.Schema) + ', ' + (Sql-Literal $row.Name) + ', ' + $parentSchema + ', ' + $parentName + ', ' + $column + ', ' + (Sql-Literal $row.File) + ', ' + $row.Line
    [void]$sql.AppendLine('insert into @objetos (tipoObjeto, schemaObjeto, nomeObjeto, schemaPai, objetoPai, nomeColuna, arquivo, linha) values (' + $values + ');')
}
if ($rows.Count -eq 0) { [void]$sql.AppendLine('-- nenhuma declaracao create/alter foi reconhecida.') }
[void]$sql.AppendLine('')
[void]$sql.AppendLine('select d.tipoObjeto, d.schemaObjeto, d.nomeObjeto, d.schemaPai, d.objetoPai, d.nomeColuna, d.arquivo, d.linha,')
[void]$sql.AppendLine('       lower(catalogo.type_desc) as tipoEncontrado,')
[void]$sql.AppendLine('       case')
[void]$sql.AppendLine("         when d.tipoObjeto = 'coluna' and catalogo.object_id is null then 'objeto pai nao localizado ou sem visibilidade'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'coluna' and lower(catalogo.type) not in ('u','v') then 'tipo incorreto para objeto pai'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'coluna' and coluna.column_id is not null then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'coluna' then 'coluna nao localizada ou sem visibilidade'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'tabela' and lower(catalogo.type) = 'u' then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'view' and lower(catalogo.type) = 'v' then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'trigger' and lower(catalogo.type) = 'tr' and (d.objetoPai is null or triggerPai.object_id is not null) then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'trigger_ddl' then 'revisao manual: trigger de banco ou servidor'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'sequence' and lower(catalogo.type) = 'so' then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'procedure' and lower(catalogo.type) in ('p','pc') then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'funcao' and lower(catalogo.type) in ('fn','if','tf','fs','ft','af') then 'ok'")
[void]$sql.AppendLine("         when d.tipoObjeto = 'sinonimo' and lower(catalogo.type) = 'sn' then 'ok'")
[void]$sql.AppendLine("         when catalogo.object_id is null then 'objeto nao localizado ou sem visibilidade'")
[void]$sql.AppendLine("         else 'objeto localizado com tipo ou objeto pai diferente' end as resultado")
[void]$sql.AppendLine('from @objetos d')
[void]$sql.AppendLine('outer apply (')
[void]$sql.AppendLine('    select top (1) o.object_id, o.type, o.type_desc')
[void]$sql.AppendLine('    from sys.objects o')
[void]$sql.AppendLine('    join sys.schemas s on s.schema_id = o.schema_id')
[void]$sql.AppendLine("    where s.name = case when d.tipoObjeto = 'coluna' then d.schemaPai else d.schemaObjeto end")
[void]$sql.AppendLine("      and o.name = case when d.tipoObjeto = 'coluna' then d.objetoPai else d.nomeObjeto end")
[void]$sql.AppendLine(') catalogo')
[void]$sql.AppendLine('outer apply (select top (1) c.column_id from sys.columns c where c.object_id = catalogo.object_id and c.name = d.nomeColuna) coluna')
[void]$sql.AppendLine('outer apply (')
[void]$sql.AppendLine('    select top (1) p.object_id')
[void]$sql.AppendLine('    from sys.triggers t')
[void]$sql.AppendLine('    join sys.objects p on p.object_id = t.parent_id')
[void]$sql.AppendLine('    join sys.schemas ps on ps.schema_id = p.schema_id')
[void]$sql.AppendLine('    where t.object_id = catalogo.object_id')
[void]$sql.AppendLine('      and ps.name = d.schemaPai and p.name = d.objetoPai')
[void]$sql.AppendLine(') triggerPai')
[void]$sql.AppendLine('order by d.arquivo, d.linha, d.tipoObjeto, d.schemaObjeto, d.nomeObjeto, d.nomeColuna;')

if ($manual.Count -gt 0) {
    [void]$sql.AppendLine('')
    [void]$sql.AppendLine('-- itens para revisao manual')
    [void]$sql.AppendLine('select * from (values')
    $manualValues = foreach ($item in $manual) { '(' + (Sql-Literal $item.File) + ', ' + $item.Line + ', ' + (Sql-Literal $item.Reason) + ')' }
    [void]$sql.AppendLine('    ' + ($manualValues -join ",`r`n    "))
    [void]$sql.AppendLine(') itensRevisao(arquivo, linha, motivo) order by arquivo, linha;')
}

[System.IO.File]::WriteAllText($outputPath, $sql.ToString(), (New-Object System.Text.UTF8Encoding($true)))

$rollbackName = '01_drop_artefatos.sql'
$rollbackSql = New-Object System.Text.StringBuilder
[void]$rollbackSql.AppendLine('use ' + $databaseQuoted)
[void]$rollbackSql.AppendLine('go')
[void]$rollbackSql.AppendLine('-- rollback gerado para objetos CREATE e adicoes ALTER TABLE ADD reconhecidas.')
$createdTables = @{}
foreach ($item in $rollbackObjects) {
    if ($item.Type -eq 'tabela') { $createdTables[($item.Schema + '|' + $item.Name).ToLowerInvariant()] = $true }
}
$rollbackPriority = @{ trigger=0; view=1; funcao=1; procedure=1; sinonimo=1; sequence=1; constraint=2; indice=2; coluna=3; tabela=4 }
$rollbackOrdered = @($rollbackObjects | Where-Object {
    $_.Type -ne 'coluna' -or -not $createdTables.ContainsKey(($_.ParentSchema + '|' + $_.ParentName).ToLowerInvariant())
} | Sort-Object @{ Expression={ $rollbackPriority[$_.Type] } }, @{ Expression={ $_.File }; Descending=$true }, @{ Expression={ $_.Line }; Descending=$true })
foreach ($item in $rollbackOrdered) {
    $qualified = (Quote-SqlIdentifier $item.Schema) + '.' + (Quote-SqlIdentifier $item.Name)
    switch ($item.Type) {
        'tabela' { [void]$rollbackSql.AppendLine('drop table ' + $qualified + ';') }
        'view' { [void]$rollbackSql.AppendLine('drop view ' + $qualified + ';') }
        'procedure' { [void]$rollbackSql.AppendLine('drop procedure ' + $qualified + ';') }
        'funcao' { [void]$rollbackSql.AppendLine('drop function ' + $qualified + ';') }
        'sequence' { [void]$rollbackSql.AppendLine('drop sequence ' + $qualified + ';') }
        'sinonimo' { [void]$rollbackSql.AppendLine('drop synonym ' + $qualified + ';') }
        'trigger' { [void]$rollbackSql.AppendLine('drop trigger ' + $qualified + ';') }
        'coluna' {
            $tableName = (Quote-SqlIdentifier $item.ParentSchema) + '.' + (Quote-SqlIdentifier $item.ParentName)
            $columnName = Quote-SqlIdentifier $item.Column
            [void]$rollbackSql.AppendLine('alter table ' + $tableName + ' drop column ' + $columnName + ';')
        }
        'constraint' {
            $tableName = (Quote-SqlIdentifier $item.ParentSchema) + '.' + (Quote-SqlIdentifier $item.ParentName)
            [void]$rollbackSql.AppendLine('alter table ' + $tableName + ' drop constraint ' + (Quote-SqlIdentifier $item.Name) + ';')
        }
        'indice' {
            $tableName = (Quote-SqlIdentifier $item.ParentSchema) + '.' + (Quote-SqlIdentifier $item.ParentName)
            [void]$rollbackSql.AppendLine('drop index ' + (Quote-SqlIdentifier $item.Name) + ' on ' + $tableName + ';')
        }
    }
}
if ($rollbackOrdered.Count -eq 0) { [void]$rollbackSql.AppendLine('-- nenhum artefato reconhecido para remover.') }

$environmentPath = [System.IO.Path]::GetFullPath((Join-Path $root $pastaAmbiente))
if (-not $environmentPath.StartsWith($root.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'o caminho da pasta do ambiente esta fora da pasta parametrizada.'
}
if (Test-Path -LiteralPath $environmentPath) {
    $environmentItem = Get-Item -LiteralPath $environmentPath -Force
    if (-not $environmentItem.PSIsContainer) { throw "o caminho do ambiente existe e nao e uma pasta: $environmentPath" }
    if (($environmentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'a pasta do ambiente e um link; remova o link antes de executar.'
    }
    Get-ChildItem -LiteralPath $environmentPath -Force | Remove-Item -Recurse -Force
} else {
    New-Item -ItemType Directory -Path $environmentPath | Out-Null
}

$sourceFileNames = @($files | Select-Object -ExpandProperty Name)
$orderItems = @($sourceFileNames + $outputName | Sort-Object -Unique)
$scopeValues = @{
    'desenv' = @{
        'Global' = 'HDICENTRALDBH\DESENVHG'
        'Hdi' = 'HDICENTRALDBH\DESENVHDI'
        'Santander' = 'HDICENTRALDBH\DESENVSND'
    }
    'homolog' = @{
        'Global' = 'HDICENTRALDBH\GERLING'
        'Hdi' = 'HDICENTRALDBH'
        'Santander' = 'HDICENTRALDBH\SANTANDER'
    }
    'prod' = @{
        'Global' = 'CENTRALHG'
        'Hdi' = 'HDICENTRALDB'
        'Santander' = 'PRODSTA'
    }
}
foreach ($groupName in @('Hdi', 'Global', 'Santander')) {
    $groupPath = Join-Path $environmentPath $groupName
    New-Item -ItemType Directory -Path $groupPath -Force | Out-Null
    foreach ($file in $files) {
        Copy-Item -LiteralPath $file.FullName -Destination $groupPath -Force
    }
    Copy-Item -LiteralPath $outputPath -Destination $groupPath -Force
    [System.IO.File]::WriteAllLines((Join-Path $groupPath 'ordem.txt'), [string[]]$orderItems, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $groupPath 'escopo.txt'), $scopeValues[$pastaAmbiente][$groupName], [System.Text.Encoding]::ASCII)

    $rollbackPath = Join-Path $groupPath 'rollback'
    New-Item -ItemType Directory -Path $rollbackPath -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $rollbackPath $rollbackName), $rollbackSql.ToString(), (New-Object System.Text.UTF8Encoding($true)))
    [System.IO.File]::WriteAllText((Join-Path $rollbackPath 'ordem.txt'), $rollbackName, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $rollbackPath 'escopo.txt'), $scopeValues[$pastaAmbiente][$groupName], [System.Text.Encoding]::ASCII)
}

Write-Output "arquivos sql lidos: $($files.Count)"
Write-Output "itens de catalogo gerados: $($rows.Count)"
Write-Output "itens para revisao manual: $($manual.Count)"
Write-Output "sql gerado: $outputPath"
Write-Output "arquivos de ambiente gerados: $environmentPath"
Write-Output "artefatos de rollback reconhecidos: $($rollbackOrdered.Count)"


