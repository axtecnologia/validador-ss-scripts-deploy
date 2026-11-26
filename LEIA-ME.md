# Gerador de verificações de dependências SQL Server

## Como usar

Coloque `Gerar-Validacao.ps1` na pasta dos scripts `.sql` e execute-o no PowerShell 5.1. A pasta atual do terminal não importa:

```powershell
.\Gerar-Validacao.ps1
```

O PowerShell lê os arquivos `.sql` na pasta em que ele próprio está, em ordem alfabética, e cria `VerificarDependencias_Gerado.sql` ali. O arquivo gerado fica excluído da leitura nas execuções seguintes. O PowerShell não se conecta ao banco e não requer instalações adicionais.

Abra o SQL gerado no SSMS e execute-o no banco que deseja verificar. Ele insere as dependências identificadas em `@Dependencias` e consulta os catálogos `sys.objects` e `sys.columns`. O SQL não executa os scripts originais nem cria ou altera objetos permanentes. A saída distingue dependências encontradas no banco, previstas em uma criação anterior, removidas antes do uso, ausentes/sem visibilidade e itens para análise manual.

O schema omitido é preenchido como `dbo`. Colunas qualificadas por alias são associadas à tabela/view resolvida. Referências a objetos usados como fonte de dados são classificadas pelo DDL encontrado nos arquivos quando possível; quando o tipo não é conhecido até consultar o banco, aparecem como `objeto` e a consulta aceita tabela, view ou sinônimo.

Quando o analisador reconhece que uma dependência será criada por um arquivo anterior (ou por uma linha anterior no mesmo arquivo), o SQL gerado informa `PREVISTO EM <arquivo>` e não consulta o catálogo atual para essa referência. Para colunas, só marca essa condição quando consegue ler a lista de colunas de um `CREATE TABLE`; se não conseguir, pede análise manual. Um `DROP` anterior à referência resulta em falha prevista. O alvo de um `CREATE` não é tratado como dependência externa; os alvos de `ALTER` e `DROP` são verificados.

## Cobertura e limitações

O gerador é um analisador leve baseado em padrões T-SQL, não o parser oficial do SQL Server. Reconhece referências comuns em `FROM`, `JOIN`, `INTO`, `UPDATE`, `REFERENCES`, `EXEC`, `NEXT VALUE FOR`, chamadas de função e alvos de `ALTER`/`DROP`. Hints de tabela no formato legado, como `tabela (NOLOCK)`, não são classificados como chamadas de função.

SQL dinâmico, colunas sem qualificação, aliases ambíguos, referências remotas e alterações cujo efeito dependa da ordem são listados para análise manual. Em especial, `ALTER TABLE` não é simulado como atualização completa da lista de colunas. A saída também não consegue distinguir objeto inexistente de metadados ocultos pela permissão da conta; essa condição aparece como “não existe ou não está visível”. `PREVISTO EM` significa que o arquivo declara a criação antes do uso; não prova que a instrução de criação será bem-sucedida. Revise os itens manuais antes de considerar a validação concluída.
