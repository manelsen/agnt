# OAuth headless — o que foi entregue, com prova

Implementação de `docs/PRD-004-oauth-headless.md` segundo
`docs/RFC-004-oauth-headless.md`. Fecha o **item 8 e último** da prioridade de
`docs/DEPLOY.md`.

Binário: **1.180.392 B**. Suíte: **153 testes, 0 falhas, 0 `bad free`**.

---

## O problema, em uma frase

O fluxo de callback escuta em `127.0.0.1:33418` e abre o navegador **da mesma
máquina**. Em VPS: `xdg-open` não existe, o usuário autoriza no notebook, o
navegador tenta `127.0.0.1:33418` **do notebook**, e o agente espera 300 s por um
redirect que nunca vai chegar.

## Modos

| `AGNT_OAUTH_MODE` | comportamento |
|---|---|
| `auto` (padrão) | sem `DISPLAY`/`WAYLAND_DISPLAY` → `paste`; com display mas sem `xdg-open`/`open` → `paste`; senão `callback` |
| `callback` | fluxo antigo, listener local |
| `paste` | usuário cola a URL de retorno no terminal |
| `device` | RFC 8628, quando o servidor anuncia `device_authorization_endpoint` |

## Paste: provado de ponta a ponta com o binário

O teste dirige o agente com um FIFO no stdin (o "humano"), captura a URL de
autorização do log, "abre no navegador" com `curl` seguindo o 302, e cola a URL
de retorno de volta:

```
URL de autorização capturada (331 bytes)
URL de retorno: http://127.0.0.1:33418/callback?code=code-4b490c...&state=PQHP_aW4Y...
agente saiu com 0

[OAuth] modo de autorização: paste
[OAuth] Abra esta URL em um navegador (pode ser outra máquina):
[OAuth] Depois de autorizar, o navegador vai mostrar um erro de
[OAuth] URL de retorno (ou só o code): [OAuth] tokens salvos em /tmp/agnt_paste_home/config/oauth.json
[MCP] 'oauth-fake' expôs 1 ferramenta(s).
```

O aviso de que a página **vai dar erro** é parte do requisito: sem ele, o
usuário vê "não foi possível conectar" e conclui que o servidor OAuth está
quebrado — quando essa tela é justamente o sinal de que ele deve copiar a URL.

Aceita três formatos de colagem (URL inteira, query isolada, code puro) e recusa
`state` de outra sessão.

## Device flow: provado de ponta a ponta

```
[OAuth] modo de autorização: device
[OAuth] Em qualquer dispositivo, abra:
        https://.../device e digite o código ABCD-1234 (expira em 60 s).
[OAuth] dispositivo autorizado.
[OAuth] tokens salvos em /tmp/agnt_device_home/config/oauth.json
[MCP] 'dev-fake' expôs 1 ferramenta(s).
```

O servidor falso ganhou `--device`: anuncia `device_authorization_endpoint` e
devolve `authorization_pending` até alguém aprovar. `slow_down` dobra o intervalo
de poll (teste de unidade), porque ignorar isso faz o servidor responder
`access_denied` e matar o fluxo.

## Três bugs encontrados executando

1. **Device flow devolvia `access_token` como se fosse `code`.** O fluxo
   principal tentaria trocar o access token por outro token. Só apareceu ao
   revisar o caminho: `authorize_by_device` devolvia `string` e o chamador
   tratava como authorization code. Agora devolve `OAuth_Tokens` e o fluxo sabe
   que não há troca.
2. **`AGNT_HOME` era ignorado por `mcp.json` e `oauth.json`.** Um agente rodando
   com `AGNT_HOME=/var/lib/agnt` lia a config de MCP do `$HOME` do usuário e
   gravava os tokens fora do diretório de estado — e num serviço sem `$HOME`
   falhava com `Not_Exist`. Corrigido nos dois caminhos, coerente com a RFC 002.
3. **A mensagem de sucesso mentia.** Dizia `tokens salvos em
   ~/.agnt/config/oauth.json` mesmo gravando em `/tmp/agnt_paste_home/config/`.
   Agora imprime o caminho real.

E um ajuste de ruído: `authorization_pending` era impresso como
`token endpoint respondeu HTTP 400`, transformando o estado **normal** do device
flow em alarme a cada poll.

## Testes (23 novos)

| Área | Testes |
|---|---|
| modo | padrão `auto`, os quatro valores, `auto` → `paste` sem display, modo explícito não é sobrescrito |
| timeout | `300`, `300s`, `10m`, `1h`, espaços; inválidos caem no padrão |
| paste | URL completa, query isolada, code puro, aspas, lixo, `error=access_denied`, fragmento |
| paste (fluxo) | autoriza com URL colada, recusa `state` de outra sessão, aceita code puro, falha sem colagem |
| device | leitura da resposta, padrões quando faltam campos, sem `device_code` falha, `slow_down` dobra, instruções mostram código e URL |

Três execuções seguidas da suíte completa, todas verdes — os testes de ambiente
usam o mesmo lock dos de integração, porque o runner roda em 2 threads e um teste
apagando `AGNT_OAUTH_MODE` quebrava o outro de forma intermitente (aconteceu).

## Como usar num servidor

```bash
# Opção 1: paste (funciona com qualquer servidor que aceite loopback)
AGNT_OAUTH_MODE=paste ./agnt      # autorize no seu notebook, cole a URL

# Opção 2: device (só se o servidor anunciar)
AGNT_OAUTH_MODE=device ./agnt     # digite o código em outro dispositivo

# Opção 3: autenticar onde há navegador e copiar o token
#   rode --setup na sua máquina e copie config/oauth.json para o servidor
```

## O que continua aberto

- **Autorização sob demanda no meio de um turno** (401 → pedir ao usuário):
  exige reentrância e fila de comandos. Registrado como futuro na RFC §2.4.
- **Serviço systemd sem terminal**: `paste` não tem onde colar. O caminho é
  pré-autenticar e copiar `oauth.json` — documentado acima, não automatizado.
- **Device com `verification_uri_complete`**: implementado e testado na leitura,
  mas o servidor falso não exercita esse campo de ponta a ponta.
