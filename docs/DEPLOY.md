# Deploy — pontos cegos

> **Este documento virou histórico.** Era uma varredura; virou produto em
> `docs/PRD-002-deploy-seguro.md` (requisitos e aceite) e
> `docs/RFC-002-deadline-e-parada-limpa.md` (decisões e implementação).
> O que foi entregue está em `docs/deploy-seguro.md`, com as provas.
>
> Estado: **todos os 8 itens da tabela de prioridade estão implementados.**
> 1–3 (credenciais) e 4–6 (vida longa): `docs/PRD-002-deploy-seguro.md`,
> `docs/RFC-002-deadline-e-parada-limpa.md`, `docs/deploy-seguro.md`.
> 7 (sandbox do shell): `docs/PRD-003-sandbox-do-shell.md`,
> `docs/RFC-003-sandbox-do-shell.md`, `docs/sandbox-shell.md`.
> 8 (OAuth headless): `docs/PRD-004-oauth-headless.md`,
> `docs/RFC-004-oauth-headless.md`, `docs/oauth-headless.md`.

Varredura feita na branch `arena/fad40ab5-agnt` @ `f161a35`. Cada item abaixo foi
**verificado executando**, não deduzido do código.

O resumo: o binário é portátil e leve (1,02 MiB, ~5 MB RSS), mas o **raio de dano
é a máquina inteira**. O que falta antes de rodar em qualquer lugar que não seja
o seu notebook se divide em três grupos: credenciais, isolamento e vida longa.

---

## 1. Credenciais (o mais grave, e o mais barato de corrigir)

> **Status: 1.1, 1.2 e 1.3 corrigidos** em `temp-file-e-credenciais`. As seções
> ficam registradas com a prova original; ver "Registro de correção" no fim.

### 1.1 A API key é gravada em `0644`

```
$ ls -l ~/.agnt/config/.env
-rw-r--r-- 1 user user 28  .env        ← qualquer usuário da máquina lê
```

O `oauth.json` já é `0600` (alguém pensou nisso), mas o `.env` com
`OPENAI_API_KEY=sk-...` sai do `--setup` com o umask padrão. Prova:

```
modo do .env: Permissions{Read_Other, Read_Group, Write_User, Read_User}
```

**Correção:** `os.chmod(env_path, {.Read_User, .Write_User})` logo após escrever,
como já é feito no `save_tokens`. Uma linha.

### 1.2 A API key aparece em `ps` durante cada requisição

```
$ ps aux | grep curl
curl -sN -X POST ... -H Authorization: Bearer sk-...
```

O provider passa o token como argumento do `curl`. Qualquer usuário da máquina
lê `/proc/*/cmdline` e captura a chave — mesmo com o `.env` em `0600`.

**Correção:** passar o header por arquivo (`curl -H @arquivo` não existe, mas
`--config <(…)` sim: um arquivo de config do curl com
`header = "Authorization: Bearer …"`, modo `0600`, removido no fim). Ou trocar
`curl` por um cliente HTTP em processo (mais trabalho, mas resolve de vez).

### 1.3 O histórico inteiro da conversa fica em `/tmp` em `0644`

```
arquivo temp: /tmp/agnt_req_1795966556356924928.json
  modo: 0o644   tamanho: 4855 B
  começo: {"model":"rss","messages":[{"role":"system","content":"DIRETRIZ DE MEMÓRIA…
```

Cada turno grava o payload completo (toda a conversa, toda a memória injetada) num
arquivo previsível e legível por qualquer usuário, pelo tempo da requisição. O
nome é `agnt_req_<nanossegundos>` — previsível o bastante para um atacante local
pré-criar um symlink (o `write_entire_file` segue o link → escrita arbitrária).

O mesmo padrão existe em `agnt_tg_*.json` (Telegram), `agnt_mcp_*.json` (MCP HTTP)
e `agnt_<ns>.py` (script Python, que é **executado**).

**Correção:** `mkstemp`-equivalente (nome aleatório + `O_EXCL` + modo `0600`) para
os quatro.

---

## 2. Isolamento

### 2.1 `run_shell_command` roda como o usuário do agente, sem sandbox

Um comando destrutivo pedido pelo modelo (ou injetado numa página que ele leu)
executa com os mesmos direitos do processo. Já estava registrado como
não-objetivo da rodada anterior, mas é **o** ponto cego de deploy: nenhuma
das proteções que implementamos (confinamento de workspace, teto de contexto)
vale depois que o shell abre.

### 2.2 `HOME` ausente → o agente escreve em `/`

```
$ HOME= ./agnt
[Config] Config: /.agnt/config | Workspace: /.agnt/workspace
```

Em container/imagem sem `HOME` definido, o caminho padrão vira `/`. Se o usuário
tiver permissão, cria `/.agnt/` na raiz; se não tiver, falha de forma confusa.

**Correção:** recusar arrancar sem `HOME` (ou aceitar `AGNT_HOME` explícito) com
mensagem clara.

### 2.3 Path traversal no workspace está fechado; o resto não

`read_file`/`write_file`/`list_files` estão confinados (rodada anterior). Mas
`run_python_script` grava e executa script arbitrário no `/tmp`, e o MCP stdio
sobe qualquer comando do `mcp.json` — que é a intenção, mas significa que
**um `mcp.json` de terceiro é execução de código**.

---

## 3. Vida longa (o que só aparece depois de dias rodando)

### 3.1 Sem tratamento de sinal

```
SIGTERM → exit code -15 (morto pelo sinal, sem limpeza)
```

Verifiquei também os filhos: o servidor MCP stdio **morre junto** (não deixa
órfão), porque o pipe fecha. Mas o processo sai no meio de um turno: arquivos
temporários ficam para trás, o SQLite não recebe `wal_checkpoint` e a mensagem em
processamento é perdida. Com `Restart=always` no systemd, isso vira
"reprocessou ou perdeu a mensagem?".

### 3.2 Turno pode durar ~19 minutos no pior caso

`3 tentativas × 180 s` por chamada de LLM, e até `12 ciclos` de tool por turno:

```
3 × 180 s = 540 s por requisição
12 ciclos × 540 s ≈ 1h48 (se cada ciclo tiver 3 timeouts)
```

Na prática, com um provider lento, um turno "travado" pode ficar horas antes de
o usuário ver resposta — e não há deadline de turno.

**Correção:** deadline total por turno (ex.: 10 min) além do timeout por
requisição.

### 3.3 Logs

Tudo vai para stdout sem timestamp, sem nível e sem rotação. No systemd isso
cresce em `/var/log/journal` sem limite prático; não há `LogRateLimit` nem
`StandardOutput` configurado na unidade gerada.

### 3.4 Um único processo, um único usuário

Não há como rodar dois agentes no mesmo workspace com segurança: o
`telegram_offset` é um arquivo só (dois processos disputam o mesmo bot), e
`agnt service` instala uma unidade por usuário — dois `install` sobrescrevem.

---

## 4. Portabilidade

| Item | Situação |
|---|---|
| SQLite/mbedTLS | vendorizados; `build/agnt-static` é estático e não depende de `libsqlite3`/`libssl` |
| `curl` | obrigatório em runtime (provider, Telegram, web, MCP HTTP, OAuth) |
| `python3` | só para `run_python_script` (degrada com erro claro se faltar) |
| `systemd --user` | `agnt service install` assume Linux com systemd |
| `xdg-open` | OAuth assume navegador na máquina; em servidor headless o fluxo trava até o timeout |
| Arquitetura | sem release automatizado; build é `odin build src -o:speed` local |

O OAuth headless é o caso mais concreto: um agente em VPS não tem navegador, e o
fluxo espera o callback por 20 s×N sem alternativa documentada (device code,
colar URL).

---

## Prioridade sugerida

| # | Item | Custo | Por quê |
|---|------|-------|---------|
| 1 | `chmod 0600` no `.env` | 1 linha | segredo legível hoje |
| 2 | Token fora do argv do `curl` | ~30 linhas | segredo em `ps` a cada requisição |
| 3 | `mkstemp` nos 4 arquivos temporários | ~40 linhas | histórico e código executável em `/tmp` 0644 |
| 4 | Deadline por turno | ~20 linhas | turno de horas é pior que erro |
| 5 | SIGTERM limpo | ~40 linhas | restart do systemd vira estado sujo |
| 6 | Recusar sem `HOME`; `AGNT_HOME` | ~15 linhas | container quebra de forma confusa |
| 7 | Sandbox do shell | grande | decisão de produto, não de código |
| 8 | OAuth headless (device code) | médio | bloqueia deploy em servidor |

Os itens 1–3 são o mesmo bug em três lugares: **material sensível em local
compartilhado com permissão frouxa**. Cabem numa única PR.

---

## Registro de correção (1.1, 1.2, 1.3)

### 1.1 — `.env` agora `0600`

`setup` aplica `os.chmod(env_path, {.Read_User, .Write_User})` logo após escrever,
igual ao que o `save_tokens` já fazia no `oauth.json`.

### 1.2 — token fora do `argv`

Novo `curl_auth_config()` em `compatible.odin`: o header vai num arquivo criado
por `mkstemp` (0600) e passado com `curl --config`, apagado no fim.

Prova de que continua funcionando (o token chega ao servidor):

```
servidor recebeu auth: Bearer sk-teste | requisições: 1
['[Core] Resposta gerada: servidor viu: Bearer sk-teste']
```

Prova de que sumiu do `argv` — varredura de `/proc/*/cmdline` durante a
requisição, agora **0 ocorrências** (as 2 que a primeira medição acusou eram o
próprio script de medição contendo o texto `Bearer sk-`; filtrando por comando
`curl`, zero).

### 1.3 — temporários seguros

`src/agnt_util/tempfile.odin`: `mkstemp` + `fchmod 0600` + `O_CLOEXEC`, com API
que devolve o caminho e libera o fd. Aplicado nos quatro sítios:

| Antes | Depois |
|---|---|
| `/tmp/agnt_req_<ns>.json` (0644, payload com a conversa) | `agnt_req_XXXXXX` (0600) |
| `/tmp/agnt_tg_<ns>.json` (0644) | `agnt_tg_XXXXXX` (0600) |
| `/tmp/agnt_mcp_<ns>.json` (0644) | via `temp_file_write_once` |
| `/tmp/agnt_<ns>.py` (**executado**, 0644) | `agnt_py_XXXXXX` (0600) |

Verificação direta:

```
criado: true /tmp/agnt_teste_JMC6cH
modo: Permissions{Write_User, Read_User}   ← 0600
nomes distintos: true                       ← mkstemp, não relógio
```

Testes de regressão em `tests/workspace_test.odin`
(`test_temp_file_modo_e_nome_aleatorio`, `test_temp_file_nomes_distintos`).

### O que continua aberto

Nada aqui fecha os itens **2.x** (isolamento) e **3.x** (vida longa) — em
especial `run_shell_command` sem sandbox, SIGTERM sem limpeza e o turno sem
deadline. Ver a seção de prioridade acima.

---

## HTTP em processo: `curl` sai do caminho das credenciais

O que 1.2 fazia era paliativo. O token não ia mais em `argv`, mas continuava
indo para um arquivo em disco (0600, efêmero) e o corpo da requisição — a
conversa inteira — continuava virando arquivo temporário só porque `curl` exige
`-d @arquivo`.

Agora as requisições HTTP saem do processo. `curl` não é mais executado em
nenhum caminho do agente.

| | antes | depois |
|---|---|---|
| credencial | arquivo `--config` 0600 | só em memória |
| corpo do provider | arquivo temporário | buffer em memória |
| corpo do MCP | arquivo temporário | buffer em memória |
| corpo do Telegram | arquivo temporário | buffer em memória |
| subprocesso por requisição | 1 `curl` | 0 |
| erro de rede | `exit_code` do curl | enum `Http_Error` |
| status HTTP | `-w "%{http_code}"` colado no corpo | campo `status` |

Arquivos novos:

- `src/agnt_util/http_client.odin` — HTTP/1.1 sobre socket, com leitura
  incremental (o streaming SSE continua pedaço a pedaço), `Content-Length`,
  `Transfer-Encoding: chunked`, redirects e limites de tamanho.
- `src/agnt_util/http_url.odin` — parser de URL (recusa credenciais embutidas,
  esquemas que não sejam http/https, portas inválidas).
- `src/agnt_util/tls.odin` — TLS via mbedTLS 3.x, linkado estaticamente. A
  ponte em C fica em `vendor/tls/tls_mbedtls.c`; a CA é embutida no binário.
  O build estático (`scripts/build-static.sh`) não mostra `libssl` nem
  `libsqlite3` no `ldd`, e não depende da glibc do alvo.

### Verificação

```
HTTPS real (api.github.com)               200, corpo correto
30 requisições seguidas                  30/30, LeakSanitizer limpo
certificado auto-assinado / expirado /
host errado                              Tls_Handshake nos três
cliente sem --config (curl antigo)       não se aplica mais
token em /proc/*/cmdline                 0 ocorrências
arquivos em /tmp                         nenhum
```

### Bug encontrado no caminho (pré-existente, visível ao usuário)

O acumulador de SSE não decodificava `\uXXXX`. Todo acento vindo de provedor
que serializa assim aparecia literal: `Olá` em vez de `Olá`. Confirmado no
binário antigo (que usava curl), então não foi introduzido aqui — só foi
encontrado porque o caminho ficou observável. Corrigido com suporte a
`\uXXXX` e a pares substitutos (emoji), com teste de regressão.

### O que isso NÃO resolve

- `run_shell_command` continua sem sandbox (item 2.1 do mapa).
- Só HTTP/1.1: sem proxy, sem HTTP/2, sem compressão. Para um agente, ok.
- IPv6 no TLS funciona (SNI é passado como está), mas `dial_tcp` prefere IPv4.
