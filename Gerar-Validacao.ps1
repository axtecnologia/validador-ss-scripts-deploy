$ErrorActionPreference = 'Stop'
$root = (Get-Location).Path
$outputName = 'VerificarDependencias_Gerado.sql'
$outputPath = Join-Path $root $outputName
$files = @(Get-ChildItem -LiteralPath $root -Filter '*.sql' -File |
    Where-Object { $_.Name -ne $outputName -and $_.Name -ne 'ValidarSintaxe_Gerado.sql' } |
    Sort-Object Name)

if ($files.Count -eq 0) { throw "Nenhum arquivo .sql encontrado na pasta atual: $root" }

function ConvertTo-SqlLiteral([string] $Value) { return "N'" + $Value.Replace("'", "''") + "'" }
function Normalize-Identifier([string] $Value) {
    $v = $Value.Trim()
    if ($v.StartsWith('[') -and $v.EndsWith(']')) { return $v.Substring(1, $v.Length - 2).Replace(']]', ']') }
    if ($v.StartsWith('"') -and $v.EndsWith('"')) { return $v.Substring(1, $v.Length - 2).Replace('""', '"') }
    return $v
}
function Split-ObjectName([string] $Value) {
    $parts = @([regex]::Matches($Value, '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[^\.\s]+)') | ForEach-Object { Normalize-Identifier $_.Value })
    if ($parts.Count -eq 1) { return @{ Schema = ''; Name = $parts[0]; Valid = $true } }
    if ($parts.Count -eq 2) { return @{ Schema = $parts[0]; Name = $parts[1]; Valid = $true } }
    return @{ Schema = ''; Name = $Value; Valid = $false }
}
function Remove-SqlComments([string] $Text) {
    # Keeps newlines so reported line numbers remain useful.
    $x = [regex]::Replace($Text, '(?s)/\*.*?\*/', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
    $x = [regex]::Replace($x, '(?m)--[^\r\n]*', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
    return $x
}

$refs = New-Object System.Collections.Generic.List[object]
$manual = New-Object System.Collections.Generic.List[object]
$modelObjects = New-Object System.Collections.Generic.List[object]
$identifier = '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[A-Za-z_#@][\w$#@]*)'
$objectPattern = "$identifier(?:\s*\.\s*$identifier){0,2}"
$keywords = @('AS','ON','WHERE','SET','VALUES','SELECT','WITH','INNER','LEFT','RIGHT','FULL','CROSS','OUTER','UNION','JOIN','GROUP','ORDER','OPTION','PIVOT','UNPIVOT','TABLE','INDEX','KEY','CONSTRAINT','RETURNING')

for ($fileIndex = 0; $fileIndex -lt $files.Count; $fileIndex++) {
    $file = $files[$fileIndex]
    $cteNames = @{}
    $reader = New-Object System.IO.StreamReader($file.FullName, $true)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $code = Remove-SqlComments $raw
    foreach ($cm in [regex]::Matches($code, '(?i)(?:\bWITH|,)\s*(?<name>(?:\[[^\]]+\]|[A-Za-z_][\w$]*))\s+AS\s*\(')) {
        $cteNames[(Normalize-Identifier $cm.Groups['name'].Value)] = $true
    }

    # SQL in strings can be built from runtime values; report it for human review.
    if ($raw -match '(?is)\bsp_executesql\b|\bEXEC(?:UTE)?\s*(?:\(|@)|\bEXEC(?:UTE)?\s+[^\s;]+\s*\+') {
        $manual.Add([pscustomobject]@{ File = $file.Name; Line = 1; Reason = 'SQL dinâmico ou EXEC construído; dependências podem depender de valores em tempo de execução.' })
    }

    # Record CREATE TABLE definitions in the virtual model for subsequent files.
    $lines = $code -split "`r?`n"
    for ($ln = 0; $ln -lt $lines.Count; $ln++) {
        if ($lines[$ln] -match ("(?i)\bCREATE\s+TABLE\s+(?<obj>" + $objectPattern + ")\s*\(")) {
            $name = Split-ObjectName $Matches.obj
            $cols = New-Object System.Collections.Generic.List[string]
            $open = $true
            for ($j = $ln + 1; $j -lt $lines.Count -and $open; $j++) {
                $line = $lines[$j].Trim()
                if ($line -match '^\)') { $open = $false; break }
                if ($line -match ("^(?<col>" + $identifier + ")\s+")) {
                    $colName = Normalize-Identifier $Matches.col
                    if ($colName -notmatch '^(?i:CONSTRAINT|PRIMARY|FOREIGN|UNIQUE|CHECK|INDEX)$') { $cols.Add($colName) }
                }
            }
            if ($name.Valid) {
                $modelObjects.Add([pscustomobject]@{ FileIndex = $fileIndex; Schema = $name.Schema; Name = $name.Name; Columns = @($cols) })
            } else {
                $manual.Add([pscustomobject]@{ File = $file.Name; Line = $ln + 1; Reason = 'CREATE TABLE com nome de três partes ou formato não reconhecido.' })
            }
        }
        if ($lines[$ln] -match ("(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?(?<kind>VIEW|PROCEDURE|PROC|FUNCTION|SYNONYM)\s+(?<obj>" + $objectPattern + ")")) {
            $created = Split-ObjectName $Matches.obj
            if ($created.Valid) {
                $modelObjects.Add([pscustomobject]@{ FileIndex = $fileIndex; Schema = $created.Schema; Name = $created.Name; Columns = @() })
            }
        }
        if ($lines[$ln] -match '(?i)\bALTER\s+TABLE\b|\bDROP\s+TABLE\b|\bCREATE\s+(?:OR\s+ALTER\s+)?(?:VIEW|PROCEDURE|PROC|FUNCTION|SYNONYM)\b|\bALTER\s+(?:VIEW|PROCEDURE|PROC|FUNCTION)\b') {
            # These DDL forms can change what later files can reference; this lightweight analyzer
            # does not model all their semantics, so do not silently treat later findings as complete.
            if ($lines[$ln] -notmatch '(?i)\bCREATE\s+TABLE\b') {
                $manual.Add([pscustomobject]@{ File = $file.Name; Line = $ln + 1; Reason = 'DDL não totalmente modelado; conferir manualmente seus efeitos nos scripts seguintes.' })
            }
        }
    }

    $aliasMap = @{}
    $aliasAmbiguous = @{}
    $fromPattern = '(?is)\b(?:FROM|JOIN)\s+(?<obj>' + $objectPattern + ')\s+(?:AS\s+)?(?<alias>' + $identifier + ')'
    foreach ($m in [regex]::Matches($code, $fromPattern)) {
        $aliasName = Normalize-Identifier $m.Groups['alias'].Value
        if ($keywords -contains $aliasName.ToUpperInvariant()) { continue }
        $obj = Split-ObjectName $m.Groups['obj'].Value
        if (-not $obj.Valid) { continue }
        if ($aliasMap.ContainsKey($aliasName)) { $aliasAmbiguous[$aliasName] = $true }
        else { $aliasMap[$aliasName] = $obj }
    }

    $columnPattern = '(?<qual>' + $identifier + ')\s*\.\s*(?<col>' + $identifier + ')'
    foreach ($m in [regex]::Matches($code, $columnPattern)) {
        $qualifier = Normalize-Identifier $m.Groups['qual'].Value
        $column = Normalize-Identifier $m.Groups['col'].Value
        if ($aliasMap.ContainsKey($qualifier)) {
            if ($aliasAmbiguous.ContainsKey($qualifier)) {
                $manual.Add([pscustomobject]@{ File = $file.Name; Line = ($code.Substring(0,$m.Index).ToCharArray() | Where-Object { $_ -eq "`n" }).Count + 1; Reason = "Alias '$qualifier' aparece em escopos distintos; conferir coluna '$column'." })
                continue
            }
            $obj = $aliasMap[$qualifier]
            $refs.Add([pscustomobject]@{ FileIndex = $fileIndex; File = $file.Name; Line = ($code.Substring(0,$m.Index).ToCharArray() | Where-Object { $_ -eq "`n" }).Count + 1; Kind = 'COLUMN'; Schema = $obj.Schema; Object = $obj.Name; Column = $column })
        }
    }

    $refPattern = '(?i)\b(?:FROM|JOIN|INTO|UPDATE|REFERENCES|EXEC(?:UTE)?|MERGE\s+INTO|DELETE\s+FROM)\s+(?<obj>' + $objectPattern + ')'
    foreach ($m in [regex]::Matches($code, $refPattern)) {
        $obj = Split-ObjectName $m.Groups['obj'].Value
        $lineNo = ($code.Substring(0,$m.Index).ToCharArray() | Where-Object { $_ -eq "`n" }).Count + 1
        if (-not $obj.Valid) {
            $manual.Add([pscustomobject]@{ File = $file.Name; Line = $lineNo; Reason = 'Referência de quatro partes/servidor remoto ou identificador não reconhecido.' })
            continue
        }
        if ($cteNames.ContainsKey($obj.Name)) { continue }
        if ($obj.Name.StartsWith('#')) { continue }
        if ($obj.Name -match '^(?i:SELECT|VALUES|SET|OPENJSON|OPENXML|STRING_SPLIT|UNNEST)$') { continue }
        $refs.Add([pscustomobject]@{ FileIndex = $fileIndex; File = $file.Name; Line = $lineNo; Kind = 'OBJECT'; Schema = $obj.Schema; Object = $obj.Name; Column = '' })
    }

    if ($code -match '(?i)\bSELECT\s+(?!\*)') {
        # Unqualified columns cannot be resolved safely without a full T-SQL AST and query-scope model.
        $manual.Add([pscustomobject]@{ File = $file.Name; Line = 1; Reason = 'Consultas SELECT podem conter colunas sem alias que este analisador conservador não resolve; revisar suas referências de coluna.' })
    }
}

# Deduplicate repeated references but preserve file order and source locations.
$refs = @($refs | Sort-Object FileIndex, File, Line, Kind, Schema, Object, Column -Unique)
$allRows = New-Object System.Collections.Generic.List[string]
foreach ($r in $refs) {
    $priorObject = $false; $priorColumn = $false
    foreach ($mo in $modelObjects) {
        if ($mo.FileIndex -ge $r.FileIndex) { continue }
        if ($mo.Name -ieq $r.Object -and (($mo.Schema -ieq $r.Schema) -or (-not $r.Schema -and -not $mo.Schema))) {
            $priorObject = $true
            if ($r.Kind -eq 'COLUMN' -and ($mo.Columns | Where-Object { $_ -ieq $r.Column })) { $priorColumn = $true }
        }
    }
    $allRows.Add(('({0}, {1}, {2}, {3}, {4}, {5}, {6}, {7}, {8})' -f $r.FileIndex, (ConvertTo-SqlLiteral $r.File), $r.Line, (ConvertTo-SqlLiteral $r.Kind), (ConvertTo-SqlLiteral $r.Schema), (ConvertTo-SqlLiteral $r.Object), (ConvertTo-SqlLiteral $r.Column), [int]$priorObject, [int]$priorColumn))
}

$builder = New-Object System.Text.StringBuilder
[void]$builder.AppendLine('-- Verificacao somente leitura: consulta metadados visiveis e retorna status por referencia.')
[void]$builder.AppendLine('-- Nao executa os scripts originais nem cria/alter objetos permanentes.')
if ($allRows.Count -gt 0) {
    [void]$builder.AppendLine(';WITH refs(file_order, file_name, line_no, ref_kind, schema_name, object_name, column_name, model_object, model_column) AS (')
    [void]$builder.AppendLine('    SELECT * FROM (VALUES')
    [void]$builder.AppendLine('        ' + ($allRows -join ",`r`n        "))
    [void]$builder.AppendLine('    ) v(file_order, file_name, line_no, ref_kind, schema_name, object_name, column_name, model_object, model_column)')
    [void]$builder.AppendLine(')')
    [void]$builder.AppendLine('SELECT r.file_name AS arquivo, r.line_no AS linha, r.ref_kind AS tipo,')
    [void]$builder.AppendLine('       CASE WHEN r.schema_name = N'''' THEN NULL ELSE r.schema_name END AS [schema], r.object_name AS objeto, NULLIF(r.column_name,N'''') AS coluna,')
    [void]$builder.AppendLine('       CASE')
    [void]$builder.AppendLine('         WHEN r.ref_kind = N''OBJECT'' AND r.model_object = 1 THEN N''SUCESSO (objeto criado por script anterior)'')')
    [void]$builder.AppendLine('         WHEN r.ref_kind = N''OBJECT'' AND EXISTS (SELECT 1 FROM sys.objects o JOIN sys.schemas s ON s.schema_id=o.schema_id WHERE o.name=r.object_name AND (r.schema_name=N'''' OR s.name=r.schema_name)) THEN N''SUCESSO''')
    [void]$builder.AppendLine('         WHEN r.ref_kind = N''OBJECT'' THEN N''ANALISE MANUAL (inexistente ou metadados sem visibilidade)'')')
    [void]$builder.AppendLine('         WHEN r.ref_kind = N''COLUMN'' AND r.model_column = 1 THEN N''SUCESSO (coluna criada por script anterior)'')')
    [void]$builder.AppendLine('         WHEN EXISTS (SELECT 1 FROM sys.objects o JOIN sys.schemas s ON s.schema_id=o.schema_id JOIN sys.columns c ON c.object_id=o.object_id WHERE o.name=r.object_name AND c.name=r.column_name AND (r.schema_name=N'''' OR s.name=r.schema_name)) THEN N''SUCESSO''')
    [void]$builder.AppendLine('         WHEN EXISTS (SELECT 1 FROM sys.objects o JOIN sys.schemas s ON s.schema_id=o.schema_id WHERE o.name=r.object_name AND (r.schema_name=N'''' OR s.name=r.schema_name)) THEN N''FALHA (objeto visivel, coluna ausente)'')')
    [void]$builder.AppendLine('         ELSE N''ANALISE MANUAL (objeto inexistente ou metadados sem visibilidade)'' END AS resultado')
    [void]$builder.AppendLine('FROM refs r ORDER BY r.file_order, r.file_name, r.line_no, r.ref_kind, r.object_name, r.column_name;')
} else {
    [void]$builder.AppendLine("SELECT N'Nenhuma referencia estatica reconhecida' AS resultado;")
}
if ($manual.Count -gt 0) {
    [void]$builder.AppendLine('')
    [void]$builder.AppendLine('-- Itens que a analise estatica nao resolveu: revisar manualmente.')
    [void]$builder.AppendLine('SELECT * FROM (VALUES')
    $manualRows = foreach ($m in $manual) { '(' + (ConvertTo-SqlLiteral $m.File) + ', ' + $m.Line + ', ' + (ConvertTo-SqlLiteral $m.Reason) + ')' }
    [void]$builder.AppendLine('    ' + ($manualRows -join ",`r`n    "))
    [void]$builder.AppendLine(') v(arquivo, linha, motivo) ORDER BY arquivo, linha;')
}

[System.IO.File]::WriteAllText($outputPath, $builder.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Output "Arquivos lidos em ordem alfabetica: $($files.Count)"
Write-Output "Referencias estaticas reconhecidas: $($refs.Count)"
Write-Output "Itens para revisao manual: $($manual.Count)"
Write-Output "SQL somente leitura gerado: $outputPath"
