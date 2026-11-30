# RFC 002 — Deadline de turno, parada limpa e diretório de estado explícito

- **Status:** aceito (implementação nesta PR)
- **Data:** 2026-11-30
- **PRD:** `docs/PRD-002-deploy-seguro.md`
- **Base:** `arena/fad40ab5-agnt` @ `557f0aa` · 108 testes verdes
- **Sucede:** `docs/DEPLOY.md` (varredura; fica como registro histórico)

---

## 1. Contexto técnico

O laço é único, em `src/agnt_core/agent.odin`:

```
for {
    msg ← channel.poll            // bloqueia
    trim_history
    for {                          // ciclos de tool do MESMO turno
        provider.complete          // pode levar 3 × 180 s
        if tool_calls { run_tool_calls; continue }
        channel.send; break
    }
}
```

Três propriedades que hoje não existem:

- não há relógio no laço interno — `MAX_TOOL_ITERATIONS = 12` limita ciclos, não
  tempo;
- não há ponto de checagem entre "recebi sinal" e "estou no meio de uma
  requisição";
- o caminho de estado é derivado de `HOME` em `config.odin`, no primeiro acesso,
  sem validação e sem exclusão mútua.

## 2. Decisões

### 2.1 Onde o deadline é checado (R1)

**A. Deadline absoluto por turno, checado nos pontos de fronteira.**
`turno_inicio = time.now()` na primeira mensagem do turno; antes de cada
`provider.complete` e antes de cada `run_tool_calls`, compara-se
`time.since(turno_inicio)` com o prazo.

**B. Estimativa por etapa** (somar timeouts de cada chamada).
Rejeitada: o timeout real do provider é dinâmico (retry com backoff), então a
soma não corresponde ao tempo decorrido.

**C. Cancelamento no meio da requisição** (fechar o socket).
Rejeitada: deixa o histórico do turno com um `tool_call` sem resultado, que a
API rejeita no próximo envio. Também exige um canal de cancelamento que atravesse
`http_post`, `retry`, `sse` — muito mais superfície para o mesmo resultado
prático.

Escolhida **A**. Consequência aceita e documentada: o pior caso de um turno é
`prazo + duração_de_uma_requisição`, não exatamente `prazo`. Com
`Shell_Timeout = 60 s` e retry de 180 s, o teto real fica em ~660 s para um
prazo de 600 s.

O prazo **não** interrompe `run_tool_calls`: ele é checado antes de começar o
round. Um round pode ter 4 tools de 60 s = 240 s. É a mesma escolha do shell
(cortar no meio de um comando deixa estado pior que esperar o fim).

### 2.2 Como o sinal chega ao laço (R2)

O canal bloqueia em `poll`. Um handler de sinal que escreve numa flag global é
seguro (escrita de `atomic` em handler é async-signal-safe), mas o `poll` do
Telegram pode dormir 1 s e o do CLI pode bloquear em `readline` indefinidamente.

**Escolhido:** handler instala `stop_requested = true` (atômico) e **fecha o
stdin** no caso do CLI, o que faz `readline` retornar EOF. O `poll` do Telegram
já tem laço com `sleep`, então percebe em ≤1 s. O laço então:

1. termina o turno corrente se houver um em andamento (respeitando R1);
2. roda `shutdown()` — checkpoint do SQLite, remoção de temporários;
3. `channel.send` de despedida (melhor esforço, com timeout);
4. `os.exit(0)`.

Segundo sinal (`stop_requested` já `true`) = `_exit(1)` imediato, para
`systemctl stop` não ficar pendurado.

**Alternativa rejeitada:** `signalfd`/`sigwait` numa thread dedicada. Funciona,
mas exige que todo bloqueio seja cancelável — o mesmo problema, com mais código.

### 2.3 `AGNT_HOME` (R3)

`config.odin` resolve na primeira chamada e guarda em globais. A regra:

```
base := getenv("AGNT_HOME")
if empty(base) {
    home := getenv("HOME")
    if empty(home) → recusa (exit 1) com mensagem
    base = home + "/.agnt"
}
```

Não há retrocompatibilidade a quebrar: `$HOME/.agnt` continua o padrão. O que
muda é **falhar** em vez de escrever em `/.agnt`.

### 2.4 Trava de instância (R4)

`flock(LOCK_EX | LOCK_NB)` sobre `$AGNT_HOME/.lock`, fd mantido aberto pelo
processo inteiro (o kernel solta no exit, inclusive em crash — diferente de um
arquivo de PID, que fica obsoleto após `kill -9`).

Escrita do PID dentro do arquivo depois de obter a trava, para a mensagem do
segundo processo ser útil. `AGNT_ALLOW_MULTI=1` pula a trava.

### 2.5 Unidade systemd (R5)

Gerada por `service.odin`, hoje sem `KillSignal` nem controle de log. Acréscimos:

```ini
KillSignal=SIGTERM
TimeoutStopSec=90        # > prazo de turno + margem de shutdown
StandardOutput=journal
StandardError=journal
LogRateLimitIntervalSec=30s
LogRateLimitBurst=1000
Restart=always
RestartSec=5
StartLimitIntervalSec=300
StartLimitBurst=5
```

`TimeoutStopSec=90` porque o pior shutdown é "terminar o turno corrente"; se
passar disso o systemd manda `SIGKILL` e voltamos ao estado sujo. Valor
documentado junto com o padrão de `AGNT_TURN_DEADLINE`.

## 3. Contratos de código

### R1 — `agnt_core/turn_deadline.odin`

```odin
Turn_Clock :: struct {
    started:  time.Time,
    deadline: time.Duration,   // 0 = sem limite
}

turn_clock_begin :: proc(deadline: time.Duration) -> Turn_Clock
turn_clock_expired :: proc(c: ^Turn_Clock) -> (expired: bool, elapsed: time.Duration)
turn_deadline_from_env :: proc() -> time.Duration   // AGNT_TURN_DEADLINE, padrão 600 s
```

Testável sem agente: é só aritmética de tempo, e o teste injeta `deadline` de
200 ms.

### R2 — `agnt_core/shutdown.odin`

```odin
Shutdown_Registry: lista de callbacks (banco, temporários) com ordem
shutdown_register :: proc(f: proc())        // LIFO
shutdown_run :: proc()                      // idempotente
install_signal_handlers :: proc()
stop_requested :: proc() -> bool
```

O agente registra o fechamento do banco e a limpeza de temporários; `main.odin`
instala os handlers antes do loop.

### R3 — `config`

```odin
resolve_home :: proc() -> (base: string, ok: bool)
```

Chamada antes de qualquer escrita; `main.odin` imprime a linha de boot.

### R4 — `agnt_core/lockfile.odin`

```odin
acquire_state_lock :: proc(dir: string) -> (ok: bool, owner_pid: int)
```

## 4. Riscos

| Risco | Mitigação |
|---|---|
| Deadline folgado demais esconde turno travado | Mensagem ao usuário diz o tempo decorrido e os ciclos; log diz o mesmo |
| `SIGTERM` durante `run_tool_calls` mata comando do shell no meio | Aceito: o shell já tem teto e grupo próprio; matar o grupo é o comportamento certo |
| `flock` em NFS é instável | Documentado: o diretório de estado deve ser local |
| `AGNT_HOME` apontando para caminho inexistente | `make_directory` com erro explícito, não silencioso |
| Recusar sem `HOME` quebra imagem que já rodava | `AGNT_HOME` documentado como saída; a falha anterior era silenciosa e pior |

## 5. O que fica fora, e por quê

- **Sandbox do shell**: escolha de dependência (bwrap presente ou não). Precisa
  de RFC 003 com detecção + falha fechada, como já decidido em
  `docs/bubblewrap-decisoes.md`.
- **OAuth headless**: fluxo novo de UI, não de robustez.
- **Rotação de log**: é configuração de systemd (R5), não código.
