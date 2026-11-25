# Validador local de dependências SQL Server

Execute PowerShell 5.1 a partir da pasta que contém os arquivos `.sql`:

```powershell
& 'C:\caminho\ValidadorSql\Gerar-Validacao.ps1'
```

O gerador lê os `.sql` da pasta atual em ordem alfabética e cria `VerificarDependencias_Gerado.sql` nela. O arquivo gerado não é incluído na leitura seguinte. O PowerShell não se conecta ao banco e não requer ScriptDom.

Execute o SQL gerado manualmente no banco de desenvolvimento. Ele consulta `sys.objects`, `sys.schemas` e `sys.columns` e retorna linhas com SUCESSO, FALHA ou ANALISE MANUAL. Não executa o conteúdo original dos scripts e não cria/alter objetos permanentes.

## Escopo e cautelas

O analisador local reconhece referências comuns em `FROM`, `JOIN`, `INTO`, `UPDATE`, `REFERENCES`, `EXEC`, `MERGE` e `DELETE FROM`, além de referências `alias.coluna` quando consegue associar o alias. Modela colunas declaradas em `CREATE TABLE` para referências em arquivos posteriores.

É um analisador conservador e sem o parser oficial ScriptDom. Ele não consegue garantir a extração de toda forma válida de T-SQL. Registra para análise manual SQL dinâmico, SELECTs com colunas não qualificadas e DDL cujo efeito não modela completamente (como ALTER/DROP de objetos). A verificação de catálogo também não distingue objeto inexistente de metadados ocultos por permissões; esses casos aparecem como análise manual.

Assim, SUCESSO vale apenas para a referência reconhecida e mostrada na saída. Antes de usar o resultado para qualquer decisão, revise todos os itens ANALISE MANUAL e o conteúdo do SQL gerado.
