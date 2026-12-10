param(
    [Parameter(Position = 0)] [string] $PastaScripts = $PSScriptRoot,
    [string] $ArquivoSaida
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $PastaScripts).Path
$outputName = 'VerificarModelo_Gerado.sql'
if (-not $ArquivoSaida) { $ArquivoSaida = Join-Path $root $outputName }
$outputPath = [System.IO.Path]::GetFullPath($ArquivoSaida)
$files = @(Get-ChildItem -LiteralPath $root -Filter '*.sql' -File |
    Where-Object { [System.IO.Path]::GetFullPath($_.FullName) -ne $outputPath } |
    Sort-Object Name)
if ($files.Count -eq 0) { throw "No .sql files found in: $root" }

$identifier = '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[A-Za-z_#@][\w$#@]*)'
$objectName = "$identifier(?:\s*\.\s*$identifier){0,2}"
$rows = New-Object System.Collections.Generic.List[object]
$manual = New-Object System.Collections.Generic.List[object]
$rowKeys = @{}
$manualKeys = @{}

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
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'CREATE target name format is not supported.'; continue }
        $kind = $match.Groups['kind'].Value.ToUpperInvariant()
        $type = switch ($kind) {
            'TABLE' { 'tabela' }
            'VIEW' { 'view' }
            'TRIGGER' { 'trigger' }
            'SEQUENCE' { 'sequence' }
            { $_ -in 'PROCEDURE','PROC' } { 'procedure' }
            'FUNCTION' { 'function' }
            'SYNONYM' { 'synonym' }
        }
        $parentSchema = ''; $parentName = ''
        if ($kind -eq 'TRIGGER') {
            $afterName = $code.Substring([Math]::Min($code.Length, $match.Index + $match.Length))
            if ($afterName -match '(?is)^\s*ON\s+(?:DATABASE|ALL\s+SERVER)\b') {
                Add-Manual $file.Name $line 'Database/server DDL trigger scope requires manual catalog review.'
                Add-Row 'trigger_ddl' '' $obj.Name '' '' '' $file.Name $line
                continue
            }
            if ($afterName -match ('(?is)^\s*ON\s+(?<parent>' + $objectName + ')')) {
                $parent = Parse-Name $Matches.parent
                if ($parent.Valid) { $parentSchema = $parent.Schema; $parentName = $parent.Name }
                else { Add-Manual $file.Name $line 'Trigger parent object could not be parsed.' }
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
            } else { Add-Manual $file.Name $line 'CREATE TABLE columns could not be parsed.' }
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
            } else { Add-Manual $file.Name $line 'View found, but output columns could not be derived safely.' }
        }
    }

    $alterObjectPattern = '(?i)\bALTER\s+(?<kind>TABLE|VIEW|TRIGGER|SEQUENCE|PROCEDURE|PROC|FUNCTION)\s+(?<obj>' + $objectName + ')'
    foreach ($match in [regex]::Matches($code, $alterObjectPattern)) {
        $obj = Parse-Name $match.Groups['obj'].Value
        $line = Line-At $code $match.Index
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'ALTER target name format is not supported.'; continue }
        $kind = $match.Groups['kind'].Value.ToUpperInvariant()
        $type = switch ($kind) {
            'TABLE' { 'tabela' }
            'VIEW' { 'view' }
            'TRIGGER' { 'trigger' }
            'SEQUENCE' { 'sequence' }
            { $_ -in 'PROCEDURE','PROC' } { 'procedure' }
            'FUNCTION' { 'function' }
        }
        if ($kind -eq 'TRIGGER') {
            $alterTail = $code.Substring([Math]::Min($code.Length, $match.Index + $match.Length))
            if ($alterTail -match '(?is)^\s*ON\s+(?:DATABASE|ALL\s+SERVER)\b') {
                Add-Manual $file.Name $line 'Database/server DDL trigger scope requires manual catalog review.'
                Add-Row 'trigger_ddl' '' $obj.Name '' '' '' $file.Name $line
                continue
            }
        }
        Add-Row $type $obj.Schema $obj.Name '' '' '' $file.Name $line
        if ($kind -eq 'TABLE') {
            $tailStart = $match.Index + $match.Length
            $tail = $code.Substring($tailStart)
            if ($tail -match ('(?ims)^\s+ADD\s+(?<defs>.*?)(?=;|^\s*GO\b|^\s*(?:ALTER|CREATE|DROP|INSERT|UPDATE|DELETE|SELECT|EXEC)\b|\z)')) {
                foreach ($column in (Get-ColumnNames $Matches.defs)) {
                    Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
                }
            } elseif ($tail -match ('(?is)^\s+ALTER\s+COLUMN\s+(?<column>' + $identifier + ')\s+')) {
                $column = Identifier-Value $Matches.column
                Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line
            } elseif ($tail -match '(?is)^\s+DROP\s+COLUMN\b') {
                Add-Manual $file.Name $line 'DROP COLUMN is not checked as a present catalog object.'
            } else { Add-Manual $file.Name $line 'ALTER TABLE detected; changed columns or constraints may need manual review.' }
        }
        if ($kind -eq 'VIEW') {
            $tail = $code.Substring($match.Index + $match.Length)
            $asMatch = [regex]::Match($tail, '(?i)\bAS\b')
            if ($asMatch.Success) {
                $viewCols = Get-ViewColumns $tail ($asMatch.Index + 2)
                if ($viewCols.Parsed) {
                    foreach ($column in $viewCols.Columns) { Add-Row 'coluna' $obj.Schema $column $obj.Schema $obj.Name $column $file.Name $line }
                } else { Add-Manual $file.Name $line 'ALTER VIEW output columns could not be derived safely.' }
            }
        }
    }

    # A synonym's declared name is checked as an object; remote or external base names are not resolved here.
    if ($code -match '(?i)\bCREATE\s+SYNONYM\b') {
        if ($code -match '(?i)\bCREATE\s+SYNONYM\b[^;]+\bFOR\s+[^\s;]+\.[^\s;]+\.[^\s;]+\.[^\s;]+') {
            Add-Manual $file.Name 1 'Synonym base name is remote or four-part; review its target manually.'
        }
    }
}

$sql = New-Object System.Text.StringBuilder
[void]$sql.AppendLine('-- Generated after applying the source SQL files. Reads SQL Server catalog metadata only.')
[void]$sql.AppendLine('DECLARE @Objetos TABLE')
[void]$sql.AppendLine('(')
[void]$sql.AppendLine('    tipoobjeto VARCHAR(20) NOT NULL,')
[void]$sql.AppendLine('    schemaobjeto SYSNAME NOT NULL,')
[void]$sql.AppendLine('    nomeobjeto SYSNAME NOT NULL,')
[void]$sql.AppendLine('    esquemapai SYSNAME NULL,')
[void]$sql.AppendLine('    objetopai SYSNAME NULL,')
[void]$sql.AppendLine('    nomecoluna SYSNAME NULL,')
[void]$sql.AppendLine('    arquivo NVARCHAR(260) NOT NULL,')
[void]$sql.AppendLine('    linha INT NOT NULL')
[void]$sql.AppendLine(');')
[void]$sql.AppendLine('')
foreach ($row in $rows) {
    $parentSchema = if ($row.ParentSchema) { Sql-Literal $row.ParentSchema } else { 'NULL' }
    $parentName = if ($row.ParentName) { Sql-Literal $row.ParentName } else { 'NULL' }
    $column = if ($row.Column) { Sql-Literal $row.Column } else { 'NULL' }
    $values = (Sql-Literal $row.Type) + ', ' + (Sql-Literal $row.Schema) + ', ' + (Sql-Literal $row.Name) + ', ' + $parentSchema + ', ' + $parentName + ', ' + $column + ', ' + (Sql-Literal $row.File) + ', ' + $row.Line
    [void]$sql.AppendLine('INSERT INTO @Objetos (tipoobjeto, schemaobjeto, nomeobjeto, esquemapai, objetopai, nomecoluna, arquivo, linha) VALUES (' + $values + ');')
}
if ($rows.Count -eq 0) { [void]$sql.AppendLine('-- No CREATE/ALTER declarations were recognized.') }
[void]$sql.AppendLine('')
[void]$sql.AppendLine('SELECT d.tipoobjeto, d.schemaobjeto, d.nomeobjeto, d.esquemapai, d.objetopai, d.nomecoluna, d.arquivo, d.linha,')
[void]$sql.AppendLine('       catalogo.type_desc AS tipo_encontrado,')
[void]$sql.AppendLine('       CASE')
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND catalogo.object_id IS NULL THEN 'PARENT OBJECT NOT FOUND OR NOT VISIBLE'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND catalogo.type NOT IN ('U','V') THEN 'PARENT OBJECT HAS WRONG TYPE'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND coluna.column_id IS NOT NULL THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' THEN 'COLUMN NOT FOUND OR NOT VISIBLE'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'tabela' AND catalogo.type = 'U' THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'view' AND catalogo.type = 'V' THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'trigger' AND catalogo.type = 'TR' AND (d.objetopai IS NULL OR trigger_parent.object_id IS NOT NULL) THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'trigger_ddl' THEN 'MANUAL REVIEW: DATABASE/SERVER DDL TRIGGER'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'sequence' AND catalogo.type = 'SO' THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'procedure' AND catalogo.type IN ('P','PC') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'function' AND catalogo.type IN ('FN','IF','TF','FS','FT','AF') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'synonym' AND catalogo.type = 'SN' THEN 'OK'")
[void]$sql.AppendLine("         WHEN catalogo.object_id IS NULL THEN 'OBJECT NOT FOUND OR NOT VISIBLE'")
[void]$sql.AppendLine("         ELSE 'OBJECT EXISTS WITH DIFFERENT TYPE OR PARENT' END AS resultado")
[void]$sql.AppendLine('FROM @Objetos d')
[void]$sql.AppendLine('OUTER APPLY (')
[void]$sql.AppendLine('    SELECT TOP (1) o.object_id, o.type, o.type_desc')
[void]$sql.AppendLine('    FROM sys.objects o')
[void]$sql.AppendLine('    JOIN sys.schemas s ON s.schema_id = o.schema_id')
[void]$sql.AppendLine("    WHERE s.name = CASE WHEN d.tipoobjeto = 'coluna' THEN d.esquemapai ELSE d.schemaobjeto END")
[void]$sql.AppendLine("      AND o.name = CASE WHEN d.tipoobjeto = 'coluna' THEN d.objetopai ELSE d.nomeobjeto END")
[void]$sql.AppendLine(') catalogo')
[void]$sql.AppendLine('OUTER APPLY (SELECT TOP (1) c.column_id FROM sys.columns c WHERE c.object_id = catalogo.object_id AND c.name = d.nomecoluna) coluna')
[void]$sql.AppendLine('OUTER APPLY (')
[void]$sql.AppendLine('    SELECT TOP (1) p.object_id')
[void]$sql.AppendLine('    FROM sys.triggers t')
[void]$sql.AppendLine('    JOIN sys.objects p ON p.object_id = t.parent_id')
[void]$sql.AppendLine('    JOIN sys.schemas ps ON ps.schema_id = p.schema_id')
[void]$sql.AppendLine('    WHERE t.object_id = catalogo.object_id')
[void]$sql.AppendLine('      AND ps.name = d.esquemapai AND p.name = d.objetopai')
[void]$sql.AppendLine(') trigger_parent')
[void]$sql.AppendLine('ORDER BY d.arquivo, d.linha, d.tipoobjeto, d.schemaobjeto, d.nomeobjeto, d.nomecoluna;')

if ($manual.Count -gt 0) {
    [void]$sql.AppendLine('')
    [void]$sql.AppendLine('-- MANUAL REVIEW ITEMS')
    [void]$sql.AppendLine('SELECT * FROM (VALUES')
    $manualValues = foreach ($item in $manual) { '(' + (Sql-Literal $item.File) + ', ' + $item.Line + ', ' + (Sql-Literal $item.Reason) + ')' }
    [void]$sql.AppendLine('    ' + ($manualValues -join ",`r`n    "))
    [void]$sql.AppendLine(') review_items(arquivo, linha, motivo) ORDER BY arquivo, linha;')
}

[System.IO.File]::WriteAllText($outputPath, $sql.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Output "SQL files scanned: $($files.Count)"
Write-Output "Catalog entries generated: $($rows.Count)"
Write-Output "Manual review items: $($manual.Count)"
Write-Output "Generated SQL: $outputPath"
