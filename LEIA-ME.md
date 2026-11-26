# Gerador de verificacoes de dependencias SQL Server

## Como usar

Coloque `Gerar-Validacao.ps1` na pasta dos scripts `.sql` e execute-o no PowerShell 5.1. A pasta atual do terminal nao importa:

```powershell
.\Gerar-Validacao.ps1
```

Para executar com dois cliques e manter a janela aberta para ler erros, use `Executar-Gerador.cmd` na mesma pasta.

O PowerShell le os arquivos `.sql` na pasta em que ele proprio esta, em ordem alfabetica, e cria `VerificarDependencias_Gerado.sql` ali. O arquivo gerado fica excluido da leitura nas execucoes seguintes. O PowerShell nao se conecta ao banco e nao requer instalacoes adicionais.

Abra o SQL gerado no SSMS e execute-o no banco que deseja verificar. Ele insere as dependencias identificadas em `@Dependencias` e consulta `sys.schemas`, `sys.objects` e `sys.columns`, comparando schema e nome explicitamente. O SQL nao executa os scripts originais nem cria ou altera objetos permanentes. A saida distingue dependencias encontradas no banco, previstas em uma criacao anterior, removidas antes do uso, ausentes/sem visibilidade e itens para analise manual.

O schema omitido e preenchido como `dbo`. Colunas qualificadas por alias sao associadas a tabela/view resolvida. Referencias a objetos usados como fonte de dados sao classificadas pelo DDL encontrado nos arquivos quando possivel; quando o tipo nao e conhecido ate consultar o banco, aparecem como `objeto` e a consulta aceita tabela, view ou sinonimo.

Quando o analisador reconhece que uma dependencia sera criada por um arquivo anterior (ou por uma linha anterior no mesmo arquivo), o SQL gerado informa `PREVISTO EM <arquivo>` e nao consulta o catalogo atual para essa referencia. Para colunas, so marca essa condicao quando consegue ler a lista de colunas de um `CREATE TABLE`; se nao conseguir, pede analise manual. Um `DROP` anterior a referencia resulta em falha prevista. O alvo de um `CREATE` nao e tratado como dependencia externa; os alvos de `ALTER` e `DROP` sao verificados.

## Cobertura e limitacoes

O gerador e um analisador leve baseado em padroes T-SQL, nao o parser oficial do SQL Server. Reconhece referencias comuns em `FROM`, `JOIN`, `INSERT [INTO]`, `UPDATE`, `UPDATE STATISTICS`, `REFERENCES`, `EXEC`, `NEXT VALUE FOR`, chamadas de funcao e alvos de `ALTER`/`DROP`. Listas de colunas apos o alvo de `INSERT`, assinaturas de procedures e hints de tabela no formato legado, como `tabela (NOLOCK)`, nao sao classificados como chamadas de funcao.

SQL dinamico, colunas sem qualificacao, aliases ambiguos, referencias remotas e alteracoes cujo efeito dependa da ordem sao listados para analise manual. Em especial, `ALTER TABLE` nao e simulado como atualizacao completa da lista de colunas. A saida tambem nao consegue distinguir objeto inexistente de metadados ocultos pela permissao da conta; essa condicao aparece como "nao existe ou nao esta visivel". `PREVISTO EM` significa que o arquivo declara a criacao antes do uso; nao prova que a instrucao de criacao sera bem-sucedida. Revise os itens manuais antes de considerar a validacao concluida.
