# PRD — OAuth headless: autorizar de um servidor sem navegador

**Status:** ativo · **Versão:** 1.0 · **Data:** 2026-11-30
**Base:** `arena/fad40ab5-agnt` @ `3cea98c` · **RFC:** `docs/RFC-004-oauth-headless.md`

---

## 1. Problema

Último item aberto do `docs/DEPLOY.md`. O fluxo OAuth assume navegador na mesma
máquina que o agente. Em VPS:

- `xdg-open` não existe; o código imprime a URL e espera o redirect **local**;
- o usuário abre a URL no notebook, autoriza, e o navegador tenta
  `127.0.0.1:33418` **do notebook** — o redirect nunca chega;
- resultado: **300 s de espera** (`OAUTH_TIMEOUT`) e um erro que não explica nada;
- pior: o agent fica parado no boot, sem falar com os outros servidores MCP.

Ou seja: um servidor MCP remoto protegido por OAuth simplesmente não conecta em
ambiente headless, que é onde deploy acontece.

## 2. Objetivos

1. **Autorizar sem navegador na máquina do agente**, colando a URL de retorno
   no terminal.
2. **Usar device code quando o servidor anunciar** (RFC 8628), sem interação
   além de mostrar código e URL.
3. **Nunca esperar em silêncio**: toda espera tem prazo e mensagem do que fazer.
4. **Nada muda para quem tem navegador** — o fluxo atual continua o padrão nesse
   caso.

### Não-objetivos

- **Autorização sob demanda no meio de um turno** (401 → pedir ao usuário): exige
  reentrância no turno e uma fila de comandos. Registrado como futuro.
- **Terminal interativo para serviço systemd.** Um agente sem terminal não tem
  onde colar; o caminho é pré-autenticar e copiar `oauth.json`. Documentado.
- **Servidor OAuth próprio, mTLS, PIN, etc.**

## 3. Requisitos

### R1 — Escolha de modo

- `AGNT_OAUTH_MODE` ∈ `auto` (padrão) | `callback` | `paste` | `device`.
- `auto`: sem `DISPLAY` e sem `WAYLAND_DISPLAY` → `paste`; com display mas sem
  `xdg-open`/`open` → `paste`; senão `callback`.

### R2 — Paste-URL

- Imprime a URL e **avisa que a página vai dar erro** (senão o usuário desiste).
- Aceita URL completa, query isolada ou só o `code`.
- `state` validado quando presente.
- Prazo configurável, com mensagem final de como renovar.

### R3 — Device code

- Descoberta via `device_authorization_endpoint` nos metadados.
- Respeita `interval` e `slow_down`.
- Mensagem clara: `vá em <verification_uri> e digite <user_code>`.

### R4 — Timeout em segundos, com sufixo

- `AGNT_OAUTH_TIMEOUT` aceita `300`, `300s`, `10m`, `1h`.
- Valor inválido: aviso e padrão, nunca 10 s por acidente.

## 4. Métricas de aceite

| Requisito | Prova |
|---|---|
| R1 | testes de `oauth_mode_from_env` e `oauth_mode_resolve` (com/sem DISPLAY) |
| R2 | teste de ponta a ponta contra o servidor OAuth falso: autoriza colando a URL, token salvo |
| R2 | testes de `parse_pasted_redirect` (URL, query, code puro, lixo, state) |
| R3 | testes de `read_device_authorization` e `device_poll_interval` (`slow_down` dobra) |
| R4 | testes de `parse_seconds` (com e sem sufixo, inválido) |
