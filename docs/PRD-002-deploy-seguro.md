# PRD — Deploy seguro: do "roda no meu notebook" ao "roda num servidor"

**Status:** ativo · **Versão:** 2.0 · **Data:** 2026-11-30
**Base:** `arena/fad40ab5-agnt` @ `557f0aa` · **Sucede:** `docs/DEPLOY.md` (varredura)
**Escopo:** agente local em Odin (CLI + Telegram + MCP)

---

## 1. Problema

O `docs/DEPLOY.md` foi uma **varredura**: cada achado verificado executando, sem
prioridade de produto nem decisão de arquitetura. Ele já cumpriu o papel — três
dos oito itens (credenciais em disco, token em `argv`, temporários em `/tmp`)
foram corrigidos e as provas ficaram registradas lá.

O que sobrou não é uma lista de bugs: são **três perguntas de produto** que o
código não responde hoje.

1. **Quanto tempo um turno pode durar?** Hoje, até ~1h48 no pior caso
   (12 ciclos × 3 tentativas × 180 s). O usuário de Telegram não sabe se o bot
   travou ou está pensando.
2. **O que acontece quando o processo morre?** Hoje `SIGTERM` mata sem limpeza:
   temporário fica, SQLite não faz checkpoint, a mensagem em processamento
   some. Com `Restart=always` no systemd, isso vira "reprocessou ou perdeu?".
3. **Onde o agente pode escrever?** Hoje depende de `HOME` estar definido; sem
   ele o caminho vira `/`, e em container a falha é confusa.

A varredura também mostrou que o **raio de dano é a máquina inteira**
(`run_shell_command` sem sandbox). Isso continua sendo decisão de produto e
**não entra neste escopo** — segue como item aberto, agora com RFC própria a
fazer quando houver escolha de dependência de plataforma.

## 2. Objetivos

1. **Todo turno termina**, com prazo conhecido e mensagem clara ao usuário
   quando o prazo estoura.
2. **O processo encerra limpo** ao receber `SIGTERM`/`SIGINT`: banco fechado,
   temporários removidos, mensagem em processamento preservada ou descartada de
   forma explícita — nunca perdida em silêncio.
3. **O agente sabe onde está**: `AGNT_HOME` explícito, `HOME` ausente recusado
   com mensagem acionável, nada de escrever em `/` por acidente.
4. **Rodar dois agentes no mesmo host não corrompe estado**: trava de processo
   sobre o diretório de estado.

### Não-objetivos (explícitos)

- **Sandbox do shell** (`bwrap`, seccomp, cgroups). Decisão de plataforma já
  registrada em `docs/bubblewrap-decisoes.md`; precisa de RFC própria.
- **OAuth headless / device code.** Depende de suporte do provedor OAuth e de
  um fluxo interativo novo; não cabe aqui.
- **Rotação de logs própria.** O item 3.3 do `DEPLOY.md` é resolvido por
  configuração de systemd (`StandardOutput`, `LogRateLimit`), não por código.
- Multi-tenant, servidor MCP, HTTP/2.

## 3. Requisitos

### R1 — Deadline por turno (P0)

- Prazo total configurável (`AGNT_TURN_DEADLINE`, padrão **600 s**).
- Checado **entre** chamadas ao provedor e entre ciclos de tool — não no meio de
  uma requisição (cancelar socket no meio deixa o histórico inconsistente).
- Ao estourar: mensagem ao usuário dizendo quantos ciclos rodaram e quanto tempo
  passou; o turno encerra; o loop volta a ouvir o canal.
- Prazo de 0 ou negativo = sem limite (escape explícito, para debug).

### R2 — Encerramento limpo (P0)

- `SIGTERM`/`SIGINT` viram **pedido de parada**, não morte imediata: o laço
  percebe na próxima checagem, termina o turno corrente (respeitando R1) e sai
  com código 0.
- No caminho de saída: `sqlite3_close` (com `wal_checkpoint(TRUNCATE)` antes),
  remoção dos temporários rastreados, mensagem de despedida no canal.
- Segundo sinal = saída imediata (não travar um `systemctl stop`).

### R3 — `AGNT_HOME` e `HOME` ausente (P1)

- `AGNT_HOME` tem precedência sobre `HOME`; o caminho de estado é
  `$AGNT_HOME/...` (ou `$HOME/.agnt/...` sem ele).
- Sem `AGNT_HOME` e sem `HOME`: **recusar arrancar** com mensagem que diz o que
  fazer — exceto `--setup`, que pode perguntar/avisar.
- O caminho efetivo é impresso no boot (uma linha), para não haver dúvida sobre
  onde o estado está.

### R4 — Instância única por diretório de estado (P1)

- Trava exclusiva (`flock`) sobre `$AGNT_HOME/.lock` na inicialização.
- Segundo processo: mensagem clara com o PID do dono e saída com código != 0.
- Escape explícito (`AGNT_ALLOW_MULTI=1`) para quem sabe o que está fazendo.

### R5 — Unidade systemd que não perde mensagem (P1)

- `KillSignal=SIGTERM`, `TimeoutStopSec` compatível com R2.
- `StandardOutput=journal`, `LogRateLimitIntervalSec`/`LogRateLimitBurst`.
- `Restart=always` mantido, mas com `RestartSec` e limite de rajada.

## 4. Métricas de aceite

| Requisito | Prova |
|---|---|
| R1 | teste com prazo de 200 ms e provider falso lento: turno encerra em < 1 s com mensagem; `AGNT_TURN_DEADLINE=0` não corta |
| R2 | `kill -TERM` no binário real: exit 0, `.db-wal` ausente/vazio, nenhum temporário em `/tmp`, mensagem de despedida no log |
| R3 | `env -u HOME ./agnt` → mensagem e exit 1; `AGNT_HOME=/tmp/x ./agnt` → estado em `/tmp/x` |
| R4 | dois processos simultâneos: o segundo sai com mensagem citando o PID do primeiro |
| R5 | arquivo de unidade gerado contém as diretivas; `systemd-analyze verify` quando disponível |

## 5. Ordem de entrega

Uma PR, cinco commits, na ordem R1 → R3 → R4 → R2 → R5. R1 e R2 compartilham o
laço; R3 e R4 compartilham a inicialização; R5 é consequência de R2.
