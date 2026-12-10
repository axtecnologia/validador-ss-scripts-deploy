# SQL Server catalog verification generator

## Workflow

This version is for running the verification after the deployment scripts have been applied.

The Centura application passes the folder containing the `.sql` files to PowerShell. PowerShell scans those files in alphabetical order, extracts recognized `CREATE` and `ALTER` declarations, and generates `VerificarModelo_Gerado.sql` in the input folder. The generated SQL checks those declarations against SQL Server catalog views. It does not execute the source scripts and does not create or alter permanent database objects.

Example invocation from Centura or a command line:

```text
powershell.exe -NoLogo -File "C:\tools\Gerar-Validacao.ps1" -PastaScripts "C:\deploy\sql"
```

For local use, place `Gerar-Validacao.ps1` beside the SQL files and run it without arguments in PowerShell 5.1. `Executar-Gerador.cmd` does this with a double-click and keeps the console open so errors remain visible.

## What is checked

- Tables, views, triggers, sequences, procedures, functions, and synonyms.
- Columns declared in `CREATE TABLE`, `ALTER TABLE ... ADD`, and `ALTER TABLE ... ALTER COLUMN` statements.
- View output columns when they are explicitly listed in the view declaration or can be derived from simple SELECT expressions.
- A trigger's parent table when the `ON schema.table` declaration is recognized.

The output reports `OK`, a missing object/column, a type or parent mismatch, or a manual-review item. The check uses `sys.schemas`, `sys.objects`, `sys.columns`, and trigger metadata after the scripts have run.

## Limits

The generator uses a lightweight T-SQL pattern reader because ScriptDom is not installed on the corporate machine. It does not cover every valid T-SQL grammar form. Complex view projections, uncommon DDL forms, database/server DDL triggers, and dynamic SQL may be listed for manual review or may need additional recognition rules. Review the generated SQL and all manual-review rows before relying on the result.
