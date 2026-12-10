# gerador de verificacao do catalogo do sql server

## fluxo

Este gerador deve ser executado depois que os scripts de implantacao forem aplicados.

O centura informa ao powershell o caminho da pasta e o nome do banco. O powershell le os arquivos `.sql` da pasta em ordem alfabetica, extrai declaracoes `create` e `alter` reconhecidas e cria `verificarModelo.sql` na pasta informada. O sql gerado comeca com `use [banco]` e `go`, consulta o catalogo do sql server e nao executa os arquivos de origem nem altera objetos permanentes.

Exemplo de chamada pelo centura ou por linha de comando:

```text
powershell.exe -NoLogo -File "C:\tools\Gerar-Validacao.ps1" -pastaScripts "C:\deploy\sql" -bancoDados "segcen"
```

Para uso local, coloque `Gerar-Validacao.ps1` junto dos arquivos sql. Execute-o no powershell 5.1 com `-bancoDados "segcen"`. O caminho da pasta e opcional quando o script esta dentro dela. `Executar-Gerador.cmd` pede o banco e mantem a janela aberta para mostrar erros.

## verificacoes

- Tabelas, views, triggers, sequences, procedures, funcoes e sinonimos.
- Colunas declaradas em `create table`, `alter table ... ADD` e `alter table ... alter column`.
- Colunas de saida de views quando estao explicitadas na declaracao ou podem ser extraidas de expressoes simples do `select`.
- Tabela pai de triggers quando a declaracao `ON schema.tabela` e reconhecida.

O resultado indica `ok`, objeto/coluna ausente, tipo ou tabela pai divergente, ou revisao manual. O sql consulta `sys.schemas`, `sys.objects`, `sys.columns` e metadados de triggers depois da aplicacao dos scripts.

## limites

O gerador usa leitura T-sql por padroes porque scriptdom nao esta instalado na maquina corporativa. Nem toda forma valida de T-sql e coberta. Projecoes complexas de views, DDL incomum, triggers de banco/servidor e sql dinamico podem exigir revisao manual. Revise o sql gerado e todos os itens manuais antes de confiar no resultado.



