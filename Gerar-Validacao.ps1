# Executar no PowerShell 5.1. Os arquivos são lidos da pasta deste .ps1.
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$outputName = 'VerificarDependencias_Gerado.sql'
$outputPath = Join-Path $root $outputName
$files = @(Get-ChildItem -LiteralPath $root -Filter '*.sql' -File |
    Where-Object { $_.Name -ne $outputName -and $_.Name -ne 'ValidarSintaxe_Gerado.sql' } |
    Sort-Object Name)
if ($files.Count -eq 0) { throw "Nenhum arquivo .sql encontrado na pasta atual: $root" }

function Sql-Literal([string] $s) { "N'" + $s.Replace("'", "''") + "'" }
function Identifier-Value([string] $s) {
    $s = $s.Trim()
    if ($s.StartsWith('[') -and $s.EndsWith(']')) { return $s.Substring(1, $s.Length - 2).Replace(']]', ']') }
    if ($s.StartsWith('"') -and $s.EndsWith('"')) { return $s.Substring(1, $s.Length - 2).Replace('""', '"') }
    return $s
}
function Parse-Name([string] $s) {
    $id = '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[A-Za-z_#@][\w$#@]*)'
    $parts = @([regex]::Matches($s, $id) | ForEach-Object { Identifier-Value $_.Value })
    if ($parts.Count -eq 1) { return [pscustomobject]@{ Schema='dbo'; Name=$parts[0]; Valid=($parts[0] -notmatch '^[@#]') } }
    if ($parts.Count -eq 2) { return [pscustomobject]@{ Schema=$parts[0]; Name=$parts[1]; Valid=$true } }
    return [pscustomobject]@{ Schema=''; Name=$s.Trim(); Valid=$false }
}
function Read-CreateTableColumns([string] $text, [int] $openIndex) {
    if ($openIndex -lt 0 -or $openIndex -ge $text.Length -or $text[$openIndex] -ne '(') {
        return [pscustomobject]@{ Parsed=$false; Columns=@() }
    }
    $depth = 0
    $start = $openIndex + 1
    $parts = New-Object System.Collections.Generic.List[string]
    $closeIndex = -1
    for ($i = $openIndex; $i -lt $text.Length; $i++) {
        if ($text[$i] -eq '(') { $depth++ }
        elseif ($text[$i] -eq ')') {
            $depth--
            if ($depth -eq 0) {
                $parts.Add($text.Substring($start, $i - $start))
                $closeIndex = $i
                break
            }
        }
        elseif ($text[$i] -eq ',' -and $depth -eq 1) {
            $parts.Add($text.Substring($start, $i - $start))
            $start = $i + 1
        }
    }
    if ($closeIndex -lt 0) { return [pscustomobject]@{ Parsed=$false; Columns=@() } }
    $columns = New-Object System.Collections.Generic.List[string]
    foreach ($part in $parts) {
        $trimmed = $part.Trim()
        if ($trimmed -match ('^(?<n>' + $identifier + ')\s+')) {
            $columnName = Identifier-Value $Matches.n
            if ($columnName -notmatch '^(?i:CONSTRAINT|PRIMARY|FOREIGN|UNIQUE|CHECK|INDEX)$') { $columns.Add($columnName) }
        }
    }
    return [pscustomobject]@{ Parsed=$true; Columns=@($columns) }
}
function Blank-Comments([string] $s) {
    $s = [regex]::Replace($s, '(?s)/\*.*?\*/', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
    return [regex]::Replace($s, '(?m)--[^\r\n]*', { param($m) ($m.Value -replace '[^\r\n]', ' ') })
}
function Blank-Strings([string] $s) {
    return [regex]::Replace($s, "'(?:''|[^'])*'", { param($m) ($m.Value -replace '[^\r\n]', ' ') })
}
function Add-Dependency([string] $type, [string] $parent, [string] $name, [string] $file, [int] $line, [int] $position) {
    $key = ($type + '|' + $parent + '|' + $name).ToLowerInvariant()
    if (-not $dependencyKeys.ContainsKey($key)) {
        $dependencyKeys[$key] = $true
        $dependencies.Add([pscustomobject]@{ Type=$type; Parent=$parent; Name=$name; File=$file; Line=$line; Position=$position; FileIndex=$script:activeFileIndex })
    }
}
function Add-Manual([string] $file, [int] $line, [string] $why) {
    $key = ($file + '|' + $line + '|' + $why).ToLowerInvariant()
    if (-not $manualKeys.ContainsKey($key)) {
        $manualKeys[$key] = $true
        $manual.Add([pscustomobject]@{ File=$file; Line=$line; Reason=$why })
    }
}

$dependencies = New-Object System.Collections.Generic.List[object]
$dependencyKeys = @{}
$manual = New-Object System.Collections.Generic.List[object]
$manualKeys = @{}
$dropEvents = New-Object System.Collections.Generic.List[object]
$knownFunctions = @{}
$knownSynonyms = @{}
$knownTables = @{}
$knownViews = @{}
$declaredObjects = New-Object System.Collections.Generic.List[object]
$identifier = '(?:\[[^\]]+(?:\]\])?\]|"(?:""|[^"])*"|[A-Za-z_#@][\w$#@]*)'
$objectName = "$identifier(?:\s*\.\s*$identifier){0,2}"
$reserved = @('AS','ON','WHERE','SET','VALUES','SELECT','WITH','INNER','LEFT','RIGHT','FULL','CROSS','OUTER','UNION','JOIN','GROUP','ORDER','OPTION','PIVOT','UNPIVOT','TABLE','INDEX','KEY','CONSTRAINT','RETURNING','NOLOCK','HOLDLOCK','READUNCOMMITTED')
$builtins = @('CAST','CONVERT','COALESCE','ISNULL','NULLIF','IIF','CHOOSE','COUNT','SUM','AVG','MIN','MAX','ROW_NUMBER','RANK','DENSE_RANK','NTILE','LAG','LEAD','ABS','ROUND','CEILING','FLOOR','LEN','LEFT','RIGHT','SUBSTRING','REPLACE','UPPER','LOWER','LTRIM','RTRIM','TRIM','GETDATE','GETUTCDATE','SYSDATETIME','NEWID','NEWSEQUENTIALID','DATEADD','DATEDIFF','DATEPART','YEAR','MONTH','DAY','TRY_CONVERT','TRY_CAST','JSON_VALUE','JSON_QUERY','OPENJSON','STRING_SPLIT','STRING_AGG','PATINDEX','CHARINDEX','FORMAT','SCOPE_IDENTITY','@@IDENTITY','IDENT_CURRENT','HASHBYTES','CHECKSUM','ISNUMERIC','XACT_STATE','ERROR_NUMBER','ERROR_MESSAGE','ERROR_LINE','ERROR_PROCEDURE','ERROR_SEVERITY','ERROR_STATE')

# First pass: declarations identify functions/synonyms whose later usages can be classified.
$firstPassIndex = 0
foreach ($file in $files) {
    $raw = [System.IO.File]::ReadAllText($file.FullName)
    $code = Blank-Strings (Blank-Comments $raw)
    $declPattern = '(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?(?<kind>TABLE|VIEW|PROCEDURE|PROC|FUNCTION|SEQUENCE|SYNONYM)\s+(?<n>' + $objectName + ')'
    foreach ($m in [regex]::Matches($code, $declPattern)) {
        $n = Parse-Name $m.Groups['n'].Value
        if ($n.Valid) {
            $line = ($code.Substring(0, $m.Index).Split("`n")).Count
            $kind = $m.Groups['kind'].Value.ToUpperInvariant()
            $columns = @()
            $columnsParsed = $true
            if ($kind -eq 'TABLE') {
                $openParen = $code.IndexOf('(', $m.Index + $m.Length)
                $tableColumns = Read-CreateTableColumns $code $openParen
                $columns = @($tableColumns.Columns)
                $columnsParsed = $tableColumns.Parsed
            }
            $declaredObjects.Add([pscustomobject]@{ FileIndex=$firstPassIndex; Line=$line; Position=$m.Index; Schema=$n.Schema; Name=$n.Name; Kind=$kind; Columns=$columns; ColumnsParsed=$columnsParsed })
        }
    }
    foreach ($m in [regex]::Matches($code, '(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?FUNCTION\s+(?<n>' + $objectName + ')')) {
        $n = Parse-Name $m.Groups['n'].Value
        if ($n.Valid) { $knownFunctions[($n.Schema + '.' + $n.Name).ToLowerInvariant()] = $true }
    }
    foreach ($m in [regex]::Matches($code, '(?i)\bCREATE\s+SYNONYM\s+(?<n>' + $objectName + ')')) {
        $n = Parse-Name $m.Groups['n'].Value
        if ($n.Valid) { $knownSynonyms[($n.Schema + '.' + $n.Name).ToLowerInvariant()] = $true }
    }
    foreach ($m in [regex]::Matches($code, '(?i)\bCREATE\s+TABLE\s+(?<n>' + $objectName + ')')) {
        $n = Parse-Name $m.Groups['n'].Value
        if ($n.Valid) { $knownTables[($n.Schema + '.' + $n.Name).ToLowerInvariant()] = $true }
    }
    foreach ($m in [regex]::Matches($code, '(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?VIEW\s+(?<n>' + $objectName + ')')) {
        $n = Parse-Name $m.Groups['n'].Value
        if ($n.Valid) { $knownViews[($n.Schema + '.' + $n.Name).ToLowerInvariant()] = $true }
    }
    $firstPassIndex++
}

for ($fileIndex = 0; $fileIndex -lt $files.Count; $fileIndex++) {
    $script:activeFileIndex = $fileIndex
    $file = $files[$fileIndex]
    $raw = [System.IO.File]::ReadAllText($file.FullName)
    $withoutComments = Blank-Comments $raw
    $code = Blank-Strings $withoutComments
    $cteNames = @{}

    foreach ($m in [regex]::Matches($code, '(?i)(?:\bWITH|,)\s*(?<n>' + $identifier + ')\s+AS\s*\(')) {
        $cteNames[(Identifier-Value $m.Groups['n'].Value).ToLowerInvariant()] = $true
    }

    # Dynamic SQL strings and unresolved control-built SQL require human review.
    if ($withoutComments -match '(?is)\bsp_executesql\b|\bEXEC(?:UTE)?\s*(?:\(|@)|\bEXEC(?:UTE)?\s+[^\s;]+\s*\+') {
        Add-Manual $file.Name 1 'SQL dinamico/EXEC construído; referências podem depender de valores em tempo de execução.'
    }
    if ($code -match '(?is)\bEXEC(?:UTE)?\s*\(') {
        Add-Manual $file.Name 1 'EXEC com expressão entre parênteses não foi expandido; revisar o SQL dinâmico.'
    }

    # Resolve aliases declared after FROM/JOIN. If an alias is reused, do not guess its scope.
    $aliases = @{}
    $ambiguousAliases = @{}
    $sourcePattern = '(?is)\b(?:FROM|JOIN)\s+(?<obj>' + $objectName + ')(?:\s+(?:AS\s+)?(?<alias>' + $identifier + '))?'
    foreach ($m in [regex]::Matches($code, $sourcePattern)) {
        $obj = Parse-Name $m.Groups['obj'].Value
        if (-not $obj.Valid) { continue }
        if ($cteNames.ContainsKey($obj.Name.ToLowerInvariant())) { continue }
        $alias = ''
        if ($m.Groups['alias'].Success) { $alias = Identifier-Value $m.Groups['alias'].Value }
        if (-not $alias -or $reserved -contains $alias.ToUpperInvariant()) { $alias = $obj.Name }
        $key = $alias.ToLowerInvariant()
        if ($aliases.ContainsKey($key) -and (($aliases[$key].Schema + '.' + $aliases[$key].Name) -ne ($obj.Schema + '.' + $obj.Name))) {
            $ambiguousAliases[$key] = $true
        } else { $aliases[$key] = $obj }
    }

    # Relation references. A relation may be a table, view, or synonym; the generated SQL checks all three.
    $relationPattern = '(?i)\b(?:FROM|JOIN|INTO|UPDATE|REFERENCES|MERGE\s+INTO|DELETE\s+FROM)\s+(?<obj>' + $objectName + ')'
    foreach ($m in [regex]::Matches($code, $relationPattern)) {
        $obj = Parse-Name $m.Groups['obj'].Value
        $line = ($code.Substring(0, $m.Index).Split("`n")).Count
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'Nome de objeto com mais partes ou formato não reconhecido.'; continue }
        if ($obj.Name.StartsWith('#') -or $obj.Name.StartsWith('@')) { continue }
        if ($cteNames.ContainsKey($obj.Name.ToLowerInvariant())) { continue }
        if ($m.Value -match '(?i)^UPDATE\s+' -and -not $m.Groups['obj'].Value.Contains('.') -and $aliases.ContainsKey($obj.Name.ToLowerInvariant())) {
            $updateSource = $aliases[$obj.Name.ToLowerInvariant()]
            if ($updateSource.Name -ine $obj.Name) { continue }
        }
        $afterName = $code.Substring([Math]::Min($code.Length, $m.Index + $m.Length)).TrimStart()
        $legacyTableHint = $afterName -match '^\(\s*(?i:NOLOCK|INDEX|HOLDLOCK|UPDLOCK|TABLOCK|TABLOCKX|READPAST|ROWLOCK|PAGLOCK|XLOCK|NOEXPAND)\b'
        if ($afterName.StartsWith('(') -and -not $legacyTableHint) { continue }
        $full = ($obj.Schema + '.' + $obj.Name).ToLowerInvariant()
        if ($knownFunctions.ContainsKey($full)) { Add-Dependency 'function' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
        elseif ($knownSynonyms.ContainsKey($full)) { Add-Dependency 'synonym' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
        elseif ($knownTables.ContainsKey($full)) { Add-Dependency 'tabela' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
        elseif ($knownViews.ContainsKey($full)) { Add-Dependency 'view' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
        else { Add-Dependency 'objeto' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
    }

    # Procedure calls (EXEC schema.proc). Built-in/system calls are excluded.
    $execPattern = '(?i)\bEXEC(?:UTE)?\s+(?:@[A-Za-z_][\w$]*\s*=\s*)?(?<obj>' + $objectName + ')'
    foreach ($m in [regex]::Matches($code, $execPattern)) {
        $obj = Parse-Name $m.Groups['obj'].Value
        if (-not $obj.Valid -or $obj.Name.StartsWith('@')) { continue }
        if ($reserved -contains $obj.Name.ToUpperInvariant()) { continue }
        if ($obj.Schema -ieq 'sys' -or ($obj.Name -match '^sp_' -and -not $m.Groups['obj'].Value.Contains('.'))) { continue }
        $line = ($code.Substring(0, $m.Index).Split("`n")).Count
        Add-Dependency 'procedure' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index
    }

    # Sequence references.
    foreach ($m in [regex]::Matches($code, '(?i)\bNEXT\s+VALUE\s+FOR\s+(?<obj>' + $objectName + ')')) {
        $obj = Parse-Name $m.Groups['obj'].Value
        $line = ($code.Substring(0, $m.Index).Split("`n")).Count
        if ($obj.Valid) { Add-Dependency 'sequence' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index }
        else { Add-Manual $file.Name $line 'Referência de sequence não reconhecida.' }
    }

    # ALTER/DROP targets are dependencies because the object must already exist.
    $ddlTargetPattern = '(?i)\b(?<action>ALTER|DROP)\s+(?<kind>TABLE|VIEW|PROCEDURE|PROC|FUNCTION|SEQUENCE|SYNONYM)\s+(?:IF\s+EXISTS\s+)?(?<obj>' + $objectName + ')'
    foreach ($m in [regex]::Matches($code, $ddlTargetPattern)) {
        $obj = Parse-Name $m.Groups['obj'].Value
        $line = ($code.Substring(0, $m.Index).Split("`n")).Count
        if (-not $obj.Valid) { Add-Manual $file.Name $line 'Alvo de ALTER/DROP não reconhecido.'; continue }
        $kind = $m.Groups['kind'].Value.ToUpperInvariant()
        $type = switch -Regex ($kind) {
            '^TABLE$' { 'tabela'; break }
            '^VIEW$' { 'view'; break }
            '^(PROCEDURE|PROC)$' { 'procedure'; break }
            '^FUNCTION$' { 'function'; break }
            '^SEQUENCE$' { 'sequence'; break }
            '^SYNONYM$' { 'synonym'; break }
        }
        Add-Dependency $type '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index
        if ($m.Groups['action'].Value -ieq 'DROP') {
            $dropEvents.Add([pscustomobject]@{ FileIndex=$fileIndex; Line=$line; Position=$m.Index; Schema=$obj.Schema; Name=$obj.Name; Kind=$kind; Action='DROP'; File=$file.Name })
        }
    }

    # User-defined scalar/table functions called by name. Built-ins are ignored.
    $functionPattern = '(?i)(?<fn>' + $objectName + ')\s*\('
    foreach ($m in [regex]::Matches($code, $functionPattern)) {
        $rawName = $m.Groups['fn'].Value
        $obj = Parse-Name $rawName
        if (-not $obj.Valid -or $builtins -contains $obj.Name.ToUpperInvariant()) { continue }
        if ($obj.Name.StartsWith('@') -or $obj.Name.StartsWith('#')) { continue }
        $functionSuffix = $code.Substring([Math]::Min($code.Length, $m.Groups['fn'].Index + $m.Groups['fn'].Length)).TrimStart()
        if ($functionSuffix -match '^\(\s*(?i:NOLOCK|INDEX|HOLDLOCK|UPDLOCK|TABLOCK|TABLOCKX|READPAST|ROWLOCK|PAGLOCK|XLOCK|NOEXPAND)\b') { continue }
        $prefixStart = [Math]::Max(0, $m.Index - 120)
        $prefix = $code.Substring($prefixStart, $m.Index - $prefixStart)
        if ($prefix -match '(?i)\bCREATE\s+(?:OR\s+ALTER\s+)?(?:TABLE|FUNCTION)\s*$') { continue }
        $full = ($obj.Schema + '.' + $obj.Name).ToLowerInvariant()
        $explicitSchema = $rawName.Contains('.')
        if ($explicitSchema -or $knownFunctions.ContainsKey($full)) {
            $line = ($code.Substring(0, $m.Index).Split("`n")).Count
            Add-Dependency 'function' '' ($obj.Schema + '.' + $obj.Name) $file.Name $line $m.Index
        }
    }

    # Alias.column and schema.object.column references.
    $threePart = '(?<schema>' + $identifier + ')\s*\.\s*(?<obj>' + $identifier + ')\s*\.\s*(?<col>' + $identifier + ')'
    $threePartMatches = @([regex]::Matches($code, $threePart))
    foreach ($m in $threePartMatches) {
        $schema = Identifier-Value $m.Groups['schema'].Value
        $obj = Identifier-Value $m.Groups['obj'].Value
        $col = Identifier-Value $m.Groups['col'].Value
        if ($schema -ieq 'sys' -or $schema -ieq 'information_schema') { continue }
        $line = ($code.Substring(0, $m.Index).Split("`n")).Count
        Add-Dependency 'coluna' ($schema + '.' + $obj) $col $file.Name $line $m.Index
    }
    $twoPart = '(?<qual>' + $identifier + ')\s*\.\s*(?<col>' + $identifier + ')'
    foreach ($m in [regex]::Matches($code, $twoPart)) {
        $insideThreePart = $false
        foreach ($three in $threePartMatches) {
            if ($m.Index -ge $three.Index -and ($m.Index + $m.Length) -le ($three.Index + $three.Length)) { $insideThreePart = $true; break }
        }
        if ($insideThreePart) { continue }
        $qual = Identifier-Value $m.Groups['qual'].Value
        $col = Identifier-Value $m.Groups['col'].Value
        $key = $qual.ToLowerInvariant()
        if ($ambiguousAliases.ContainsKey($key)) {
            $line = ($code.Substring(0, $m.Index).Split("`n")).Count
            Add-Manual $file.Name $line "Alias '$qual' é ambíguo entre escopos; conferir a coluna '$col'."
            continue
        }
        if ($aliases.ContainsKey($key)) {
            $src = $aliases[$key]
            $line = ($code.Substring(0, $m.Index).Split("`n")).Count
            Add-Dependency 'coluna' ($src.Schema + '.' + $src.Name) $col $file.Name $line $m.Index
        }
    }

    if ($code -match '(?i)\bSELECT\s+(?!\*)') {
        $line = ($code.Substring(0, $code.IndexOf('SELECT',[System.StringComparison]::OrdinalIgnoreCase)).Split("`n")).Count
        Add-Manual $file.Name $line 'Revisar colunas sem qualificação por alias: não é seguro associá-las automaticamente a uma tabela/view.'
    }
    if ($code -match '(?i)\bALTER\s+(?:TABLE|VIEW|PROCEDURE|PROC|FUNCTION|SEQUENCE|SYNONYM)\b|\bDROP\s+(?:TABLE|VIEW|PROCEDURE|PROC|FUNCTION|SEQUENCE|SYNONYM)\b') {
        Add-Manual $file.Name 1 'ALTER/DROP pode mudar a disponibilidade de dependências; revisar a sequência manualmente.'
    }
    if ($code -match '(?i)\b[A-Za-z_][\w$]*\s*\.\s*[A-Za-z_][\w$]*\s*\.\s*[A-Za-z_][\w$]*\s*\.\s*[A-Za-z_][\w$]*\b') {
        Add-Manual $file.Name 1 'Referência de quatro partes/servidor remoto exige validação manual.'
    }
    if ($code -match '(?i)\b(?:INSERT\s+INTO|UPDATE)\b') {
        Add-Manual $file.Name 1 'Revisar colunas de INSERT/UPDATE que não estejam qualificadas por alias.'
    }
}

$events = New-Object System.Collections.Generic.List[object]
foreach ($decl in $declaredObjects) {
    $events.Add([pscustomobject]@{ FileIndex=$decl.FileIndex; Line=$decl.Line; Position=$decl.Position; Schema=$decl.Schema; Name=$decl.Name; Kind=$decl.Kind; Action='CREATE'; File=$files[$decl.FileIndex].Name; Columns=$decl.Columns; ColumnsParsed=$decl.ColumnsParsed })
}
foreach ($drop in $dropEvents) { $events.Add($drop) }

# Determine the model state at the first reference to each dependency.
$outputDependencies = foreach ($d in $dependencies) {
    $refFull = if ($d.Type -eq 'coluna') { $d.Parent } else { $d.Name }
    $expectedKinds = switch ($d.Type) {
        'tabela' { @('TABLE') }
        'view' { @('VIEW') }
        'procedure' { @('PROCEDURE','PROC') }
        'function' { @('FUNCTION') }
        'sequence' { @('SEQUENCE') }
        'synonym' { @('SYNONYM') }
        'objeto' { @('TABLE','VIEW','SYNONYM','FUNCTION') }
        'coluna' { @('TABLE','VIEW') }
        default { @() }
    }
    $priorEvents = @($events | Where-Object {
        (($_.Schema + '.' + $_.Name) -ieq $refFull) -and
        ($expectedKinds -contains $_.Kind) -and
        (($_.FileIndex -lt $d.FileIndex) -or ($_.FileIndex -eq $d.FileIndex -and $_.Position -lt $d.Position))
    } | Sort-Object FileIndex, Position)
    $state = 'BANCO'; $modelFile = ''; $modelLine = $null; $detail = ''
    if ($priorEvents.Count -gt 0) {
        $last = $priorEvents[-1]
        $modelFile = $last.File; $modelLine = $last.Line
        if ($last.Action -eq 'DROP') {
            $state = 'REMOVIDO'
            $detail = 'Objeto removido antes desta referência.'
        } elseif ($d.Type -eq 'coluna') {
            if ($last.Kind -eq 'TABLE' -and $last.ColumnsParsed) {
                if ($last.Columns | Where-Object { $_ -ieq $d.Name }) { $state = 'PREVISTO' }
                else { $state = 'MANUAL'; $detail = 'Coluna não encontrada na declaração da tabela criada; verificar ALTER TABLE e a definição.' }
            } else {
                $state = 'MANUAL'
                $detail = 'O objeto é criado antes do uso, mas suas colunas não foram modeladas com segurança.'
            }
        } else { $state = 'PREVISTO' }
    }
    [pscustomobject]@{ Type=$d.Type; Parent=$d.Parent; Name=$d.Name; File=$d.File; Line=$d.Line; Position=$d.Position; FileIndex=$d.FileIndex; State=$state; ModelFile=$modelFile; ModelLine=$modelLine; Detail=$detail }
}

# One INSERT per distinct dependency. Object names without schema are normalized to dbo above.
$insertLines = foreach ($d in $outputDependencies) {
    $modelLineSql = if ($null -eq $d.ModelLine) { 'NULL' } else { [string]$d.ModelLine }
    "INSERT INTO @Dependencias (tipoobjeto, paiobjeto, nomeobjeto, arquivo_ref, linha_ref, ordem_ref, estado_modelo, arquivo_modelo, linha_modelo, detalhe_modelo) VALUES (" + (Sql-Literal $d.Type) + ', ' + (Sql-Literal $d.Parent) + ', ' + (Sql-Literal $d.Name) + ', ' + (Sql-Literal $d.File) + ', ' + $d.Line + ', ' + $d.FileIndex + ', ' + (Sql-Literal $d.State) + ', ' + $(if ($d.ModelFile) { Sql-Literal $d.ModelFile } else { 'NULL' }) + ', ' + $modelLineSql + ', ' + $(if ($d.Detail) { Sql-Literal $d.Detail } else { 'NULL' }) + ');'
}

$sql = New-Object System.Text.StringBuilder
[void]$sql.AppendLine('-- Gerado por Gerar-Validacao.ps1. Consulta somente metadados; nao executa os scripts originais.')
[void]$sql.AppendLine('DECLARE @Dependencias TABLE')
[void]$sql.AppendLine('(')
[void]$sql.AppendLine('    tipoobjeto VARCHAR(30),')
[void]$sql.AppendLine('    paiobjeto  VARCHAR(257),')
[void]$sql.AppendLine('    nomeobjeto VARCHAR(257),')
[void]$sql.AppendLine('    arquivo_ref VARCHAR(260),')
[void]$sql.AppendLine('    linha_ref INT,')
[void]$sql.AppendLine('    ordem_ref INT,')
[void]$sql.AppendLine('    estado_modelo VARCHAR(20),')
[void]$sql.AppendLine('    arquivo_modelo VARCHAR(260),')
[void]$sql.AppendLine('    linha_modelo INT,')
[void]$sql.AppendLine('    detalhe_modelo VARCHAR(500)')
[void]$sql.AppendLine(');')
[void]$sql.AppendLine('')
foreach ($line in $insertLines) { [void]$sql.AppendLine($line) }
if ($dependencies.Count -eq 0) { [void]$sql.AppendLine('-- Nenhuma dependencia estatica reconhecida.') }
[void]$sql.AppendLine('')
[void]$sql.AppendLine('SELECT d.tipoobjeto, d.paiobjeto, d.nomeobjeto, d.arquivo_ref, d.linha_ref,')
[void]$sql.AppendLine('       tipo_encontrado = catalogo.type_desc,')
[void]$sql.AppendLine('       existe = CASE')
[void]$sql.AppendLine("         WHEN d.estado_modelo = 'PREVISTO' THEN 'PREVISTO EM ' + d.arquivo_modelo + ' (linha ' + CONVERT(VARCHAR(10), d.linha_modelo) + ')' ")
[void]$sql.AppendLine("         WHEN d.estado_modelo = 'REMOVIDO' THEN 'FALHA: removido em ' + d.arquivo_modelo + ' (linha ' + CONVERT(VARCHAR(10), d.linha_modelo) + ')' ")
[void]$sql.AppendLine("         WHEN d.estado_modelo = 'MANUAL' THEN 'ANALISE MANUAL: ' + d.detalhe_modelo ")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND EXISTS (SELECT 1 FROM sys.columns c WHERE c.object_id = OBJECT_ID(d.paiobjeto) AND c.name = d.nomeobjeto) THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.paiobjeto) AND o.type = 'SN') THEN 'ANALISE MANUAL: colunas de sinonimo dependem do objeto de destino'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'coluna' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.paiobjeto)) THEN 'ATENCAO: COLUNA AUSENTE OU SEM VISIBILIDADE'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'tabela' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type = 'U') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'view' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type = 'V') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'procedure' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type IN ('P','PC')) THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'function' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type IN ('FN','IF','TF','FS','FT','AF')) THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'sequence' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type = 'SO') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'synonym' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type = 'SN') THEN 'OK'")
[void]$sql.AppendLine("         WHEN d.tipoobjeto = 'objeto' AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.object_id = OBJECT_ID(d.nomeobjeto) AND o.type IN ('U','V','SN')) THEN 'OK'")
[void]$sql.AppendLine("         ELSE 'ATENCAO! NAO EXISTE OU NAO ESTA VISIVEL' END")
[void]$sql.AppendLine('FROM @Dependencias d')
[void]$sql.AppendLine('OUTER APPLY (SELECT TOP (1) o.type_desc FROM sys.objects o WHERE o.object_id = OBJECT_ID(CASE WHEN d.tipoobjeto = ''coluna'' THEN d.paiobjeto ELSE d.nomeobjeto END)) catalogo')
[void]$sql.AppendLine('ORDER BY d.tipoobjeto, d.paiobjeto, d.nomeobjeto;')

if ($manual.Count -gt 0) {
    [void]$sql.AppendLine('')
    [void]$sql.AppendLine('-- REFERENCIAS QUE EXIGEM ANALISE MANUAL')
    [void]$sql.AppendLine('SELECT * FROM (VALUES')
    $manualSql = foreach ($m in $manual) { '(' + (Sql-Literal $m.File) + ', ' + $m.Line + ', ' + (Sql-Literal $m.Reason) + ')' }
    [void]$sql.AppendLine('    ' + ($manualSql -join ",`r`n    "))
    [void]$sql.AppendLine(') AS revisao(arquivo, linha, motivo) ORDER BY arquivo, linha;')
}

[System.IO.File]::WriteAllText($outputPath, $sql.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Output "Arquivos lidos em ordem alfabetica: $($files.Count)"
Write-Output "Dependencias inseridas: $($outputDependencies.Count)"
Write-Output "Pontos para analise manual: $($manual.Count)"
Write-Output "SQL gerado: $outputPath"
