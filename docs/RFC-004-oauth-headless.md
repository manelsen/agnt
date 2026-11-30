# RFC 004 — OAuth headless: paste-URL e device code

- **Status:** aceito (implementação nesta PR)
- **Data:** 2026-11-30
- **PRD:** `docs/PRD-004-oauth-headless.md`
- **Base:** `arena/fad40ab5-agnt` @ `3cea98c` · 131 testes verdes

---

## 1. Contexto

O fluxo OAuth de hoje assume navegador **na mesma máquina**:

```
listen(127.0.0.1:33418) → xdg-open(auth_url) → usuário autoriza → redirect
   → 127.0.0.1:33418/callback → code → troca por token
```

Em VPS: `xdg-open` não existe, então o código imprime a URL e cai em
`wait_for_callback` por `OAUTH_TIMEOUT` = **300 s**. O usuário abre a URL no
notebook, autoriza, o navegador tenta `127.0.0.1:33418` **do notebook** — que não
é a VPS. O redirect nunca chega. O resultado é 5 minutos de espera e um erro
que não explica nada.

Agrava: `AGNT_OAUTH_TIMEOUT` é lido com `strconv_port` (`strconv_port("900")` =
900, mas `strconv_port("10m")` = 10) e o listener do callback **trava no boot**,
impedindo o agente de falar com outros servidores MCP enquanto espera.

## 2. Decisões

### 2.1 Dois modos novos, escolhidos por detecção e por configuração

| modo | quando | como o código chega |
|---|---|---|
| `auto` (padrão) | decide entre `paste` e `callback` | ver abaixo |
| `callback` | comportamento atual | listener em 127.0.0.1 |
| `paste` | headless | usuário cola a URL de retorno no terminal |
| `device` | servidor anuncia device flow | polling do token endpoint |

Detecção em `auto`:

1. se `AGNT_OAUTH_MODE` está definido, ele manda;
2. sem `DISPLAY` e sem `WAYLAND_DISPLAY` → **`paste`** (não há navegador);
3. com display mas sem `xdg-open`/`open` no `PATH` → `paste`;
4. caso contrário → `callback`.

`paste` e não `device` por padrão: o device code só existe se o authorization
server anunciar `device_authorization_endpoint`, e a maioria dos MCP remotos não
anuncia. `paste` funciona em qualquer servidor que aceite `redirect_uri` de
loopback.

### 2.2 Paste-URL: o que o usuário cola

O usuário autoriza no notebook; o navegador é redirecionado para
`http://127.0.0.1:33418/callback?code=...&state=...` e **falha** (nada escuta).
O que se pede é copiar a URL da barra de endereço. O agente aceita:

- a URL inteira (`http://127.0.0.1:33418/callback?code=..&state=..`);
- só a query (`code=..&state=..`);
- só o code (`abc123`), quando a colagem perde o resto.

Em todos os casos o `state` é validado quando presente — colar URL de outra
sessão não passa.

O aviso ao usuário tem que dizer que a página **vai dar erro**. Sem isso, a
tela "não foi possível conectar" parece um problema do servidor OAuth e o
usuário desiste antes de copiar a URL.

### 2.3 Device code (RFC 8628)

```
POST device_authorization_endpoint  → device_code, user_code, verification_uri, interval
mostrar "vá em <verification_uri> e digite <user_code>"
POST token_endpoint (grant_type=urn:ietf:params:oauth:grant-type:device_code)
   a cada `interval` s, respeitando `slow_down` e `authorization_pending`
```

O intervalo e o `slow_down` são obrigatórios: ignorar `slow_down` faz o servidor
responder `access_denied` e o fluxo morre.

### 2.4 O que muda no boot

Hoje `authorize_once` bloqueia `server_start_http`, que bloqueia o boot inteiro.
Com `paste`, o boot não pode esperar entrada do usuário. Duas opções:

**A. Continuar bloqueando no boot** (escolhida, com prazo curto). O MCP é
configurado no `mcp.json`; quem sobe o agente está no terminal. A mudança é:
o prompt de colagem tem **prazo** (`AGNT_OAUTH_TIMEOUT`, padrão 300 s) e a
mensagem final diz como renovar depois.

**B. Autorização sob demanda** (primeira tool call que falhar com 401). Melhor
para um serviço, mas exige reentrância no meio de um turno e uma fila de
comandos — vira outro projeto.

Fica registrado como trabalho futuro: um agente sem terminal (systemd) não tem
como colar nada, e nesse caso o caminho é pré-autenticar na máquina com
navegador e copiar `oauth.json` (ou `device`, quando o servidor permitir).

### 2.5 `AGNT_OAUTH_TIMEOUT` em segundos, com sufixo

`strconv_port` é um parser de porta. Usar em timeout faz `10m` virar 10 s.
Nova `parse_seconds` aceita `300`, `300s`, `10m`, `1h` e recusa o resto com
aviso, caindo no padrão.

## 3. Contratos de código

`src/adapters/mcp/oauth_headless.odin`

```odin
OAuth_Mode :: enum { Auto, Callback, Paste, Device }

oauth_mode_from_env :: proc() -> OAuth_Mode          // "auto"|"callback"|"paste"|"device"
oauth_mode_resolve :: proc(mode: OAuth_Mode) -> OAuth_Mode  // resolve Auto por ambiente
parse_seconds :: proc(raw: string, default: int) -> int

// Entrada de uma linha do terminal, com prazo. Devolve "" em EOF/timeout.
read_line_with_timeout :: proc(prompt: string, timeout_s: int) -> (line: string, ok: bool)

// Interpreta o que o usuário colou. Devolve code (e state quando houver).
parse_pasted_redirect :: proc(raw: string) -> (code: string, state: string, ok: bool)

read_device_authorization :: proc(obj: json.Object) -> Device_Authorization
device_poll_interval :: proc(auth: Device_Authorization, previous: int) -> int
```

`parse_pasted_redirect` e `read_device_authorization` são puros: testáveis sem
rede e sem terminal.

## 4. Riscos

| Risco | Mitigação |
|---|---|
| Usuário cola URL de outra sessão | `state` validado quando presente; senão o servidor recusa o code |
| Colagem perde a query | aceitar code puro (documentado) |
| `paste` em máquina com navegador | `auto` prefere `callback` quando há `DISPLAY` e `xdg-open` |
| Device code ignorando `slow_down` | `device_poll_interval` dobra o intervalo em `slow_down` |
| Ficar 5 min parado no boot | prazo configurável, mensagem final diz como renovar |
| `oauth.json` com token inválido | inalterado: 401 → refresh → novo fluxo |

## 5. O que fica sem prova

O device flow **não pode ser provado** contra o servidor falso atual (ele não
anuncia `device_authorization_endpoint`). O que é provado: o parsing, o
intervalo com `slow_down` e o fluxo de paste de ponta a ponta. O roteiro para
device contra um servidor real fica em `docs/oauth-headless.md`.
