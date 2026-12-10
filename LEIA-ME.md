# gerador de verificacao do catalogo do sql server

## fluxo

Este gerador deve ser executado depois que os scripts de implantacao forem aplicados.

O centura informa ao powershell o caminho da pasta, o nome do banco e o ambiente (`desenvolvimento`, `homologacao` ou `producao`). O powershell le os arquivos `.sql` da pasta em ordem alfabetica, extrai declaracoes `create` e `alter` reconhecidas e cria `99_auto_checkGMUD.sql` na pasta informada. O sql gerado comeca com `use [banco]` e `go`, consulta o catalogo do sql server e nao executa os arquivos de origem nem altera objetos permanentes.

Na mesma pasta, o gerador cria a pasta `desenv`, `homolog` ou `prod`, conforme o ambiente. Somente a subpasta do ambiente selecionado sera esvaziada, se ja existir; os scripts de origem e os demais arquivos do diretorio parametrizado ficam intactos. O arquivo `99_auto_checkGMUD.sql` e criado ou atualizado nesse diretorio conforme solicitado. Dentro dela, cria `Hdi`, `Global` e `Santander`. Em cada pasta, copia todos os arquivos `.sql` de origem e o `99_auto_checkGMUD.sql` gerado. Tambem cria `ordem.txt` com os nomes unicos dos objetos reconhecidos e `99_auto_checkGMUD.sql`, em ordem alfabetica, e `escopo.sql` com o valor fixo correspondente ao ambiente e a pasta.

Exemplo de chamada pelo centura ou por linha de comando:

```text
powershell.exe -NoLogo -File "C:\tools\Gerar-Validacao.ps1" -pastaScripts "C:\deploy\sql" -bancoDados "segcen" -ambiente "desenvolvimento"
```

Para uso local, coloque `Gerar-Validacao.ps1` junto dos arquivos sql. Execute-o no powershell 5.1 com `-bancoDados "segcen" -ambiente "desenvolvimento"`. O caminho da pasta e opcional quando o script esta dentro dela. `Executar-Gerador.cmd` pede o banco e o ambiente, e mantem a janela aberta para mostrar erros.

## verificacoes

- Tabelas, views, triggers, sequences, procedures, funcoes e sinonimos.
- Colunas declaradas em `create table`, `alter table ... add` e `alter table ... alter column`.
- Colunas de saida de views quando estao explicitadas na declaracao ou podem ser extraidas de expressoes simples do `select`.
- Tabela pai de triggers quando a declaracao `on schema.tabela` e reconhecida.

O resultado indica `ok`, objeto/coluna ausente, tipo ou tabela pai divergente, ou revisao manual. O sql consulta `sys.schemas`, `sys.objects`, `sys.columns` e metadados de triggers depois da aplicacao dos scripts.

## limites

O gerador usa leitura T-sql por padroes porque scriptdom nao esta instalado na maquina corporativa. Nem toda forma valida de T-sql e coberta. Projecoes complexas de views, DDL incomum, triggers de banco/servidor e sql dinamico podem exigir revisao manual. Revise o sql gerado e todos os itens manuais antes de confiar no resultado.



