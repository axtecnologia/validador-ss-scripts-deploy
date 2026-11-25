# Validador local de scripts SQL Server

## Fluxo desejado

1. O PowerShell lê os arquivos `.sql` e valida a sintaxe usando o parser T-SQL 150 do SQL Server 2019.
2. O PowerShell gera outro arquivo `.sql` com as verificações de referências encontradas e as alterações de modelo reconhecidas nos scripts, na ordem em que serão aplicados.
3. Você revisa e executa manualmente o SQL gerado no banco de desenvolvimento.

O PowerShell não abre conexão com o SQL Server. O SQL de validação consulta os catálogos do banco durante a execução, usando as suas permissões, e deve usar apenas tabelas temporárias (`#...`) para organizar as verificações. Não deve executar nem incluir os scripts originais como comandos a aplicar.

## O que existe nesta pasta hoje

`Validar-Sintaxe.ps1` implementa somente a primeira etapa. Ele lê `.sql` recursivamente, valida a gramática e gera um relatório JSON. Não se conecta ao banco e não altera arquivos de banco.

```powershell
.\Validar-Sintaxe.ps1 -PastaScripts "C:\caminho\dos\scripts" -Relatorio ".\relatorio-sintaxe.json"
```

O script procura `Microsoft.SqlServer.TransactSql.ScriptDom.dll` nas pastas padrão do SQL Server/SSMS. Se a DLL estiver em outro local, informe `-ScriptDomPath`. Ele não baixa dependências. O ambiente informado usa PowerShell 5.1.

## O que ainda será construído

A geração do SQL de validação ainda não está implementada. Ela precisa extrair referências e DDL da árvore sintática do ScriptDom. O SQL gerado comparará as referências com os catálogos visíveis e com um modelo temporário que representa mudanças anteriores na sequência — por exemplo, uma tabela criada no primeiro arquivo deve ser considerada ao validar uma procedure posterior.

Aliases precisam ser resolvidos no escopo de cada consulta; schemas não serão presumidos. Quando SQL dinâmico depender de valores montados em tempo de execução ou uma alteração não puder ser interpretada com segurança, o relatório/SQL gerado deve apontar revisão humana, não aprovar silenciosamente.

Não é necessário compartilhar scripts corporativos. O desenvolvimento pode usar exemplos sintéticos. Como não teremos exemplos reais, situações não resolvidas com segurança devem ser marcadas para revisão manual.
