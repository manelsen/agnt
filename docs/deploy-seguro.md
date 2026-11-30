# Deploy seguro — o que foi entregue, com prova

Implementação de `docs/PRD-002-deploy-seguro.md` segundo
`docs/RFC-002-deadline-e-parada-limpa.md`. Substitui `docs/DEPLOY.md` como
referência de estado: lá ficou o diagnóstico, aqui fica o resultado.

Binário da rodada: `odin build src -o:speed` → **1.148.000 B**.
Suíte: **119 testes, 0 falhas, 0 `bad free`**.

---

## R1 — Prazo por turno

**Antes:** `MAX_TOOL_ITERATIONS = 12` limitava ciclos, não tempo. Com provider
lento (3 tentativas × 180 s) um turno passava de uma hora e o usuário via
"pensando..." sem saber se o bot morreu.

**Depois:** `AGNT_TURN_DEADLINE` (segundos), padrão 600. Checado nas fronteiras
do turno — antes de cada chamada ao provedor e antes de cada round de tools.

Prova, com provider falso que sempre devolve `tool_call` e prazo de 2 s:

```
[Init] Prazo por turno: 2s (AGNT_TURN_DEADLINE).
[Core] IA solicitou 1 tool calls.        ×5
[Core] Turno excedeu 2s (decorrido: 2.030338666s); encerrando.
[Assistant]: Parei: este turno passou do prazo de 2s (decorrido: 2.030338666s)
depois de 5 ciclo(s) de ferramentas. O histórico foi mantido; peça a
continuação ou reformule o pedido em partes menores.
```

O prazo **não** interrompe uma requisição aberta — decisão registrada na RFC
§2.1. Consequência medida e aceita: o pior caso é `prazo + duração de uma
requisição`, não exatamente o prazo. Com prazo de 2 s e provider de 3 s o turno
fechou normalmente; só o turno seguinte veria o estouro.

`AGNT_TURN_DEADLINE=0` desativa (escape para debug), com aviso no boot.

## R2 — Parada limpa

**Antes:** `SIGTERM` → exit `-15`, sem limpeza. `.db-wal` ficava, a mensagem em
processamento sumia, e `Restart=always` transformava isso em "reprocessou ou
perdeu?".

**Depois:** handler instala flag e fecha stdin; o laço percebe na fronteira,
termina o turno corrente, roda os hooks (checkpoint + close do SQLite) e sai com
0. Segundo sinal = `_exit(130)`, para `systemctl stop` não pendurar.

Prova com o binário real, `SIGTERM` no meio de um turno:

```
$ kill -TERM <agnt>
[Core] Sinal de parada recebido. Encerrando.
[Core] Encerrando: liberando recursos.
[Core] Fechando banco (wal_checkpoint + close).
exit code do agente: 0
```

E o diretório de estado depois:

```
-rw-r--r-- user user 16384 memory.db     ← só o .db, nenhum -wal sobrando
```

O mesmo caminho roda na saída normal (`Ctrl-D`, `/exit`, canal fechado): fechar
o banco sem checkpoint era exatamente o estado sujo que se queria evitar, e isso
não depende do motivo da saída.

## R3 — Diretório de estado explícito

**Antes:** `HOME` ausente virava `"."`, e o caminho relativo resolvia para o
cwd — `/.agnt` quando o cwd era `/`.

**Depois:** `AGNT_HOME` manda; senão `$HOME/.agnt`; sem nenhum dos dois, recusa
com instrução. O caminho efetivo é impresso no boot.

```
$ env -u HOME ./agnt
[Erro] Não sei onde guardar o estado: `HOME` não está definido.
       Rode com HOME definido ou aponte AGNT_HOME para um diretório seu:
         AGNT_HOME=/var/lib/agnt ./agnt
exit=1

$ AGNT_HOME=/tmp/agnt_prova_home env -u HOME ./agnt
[Config] Estado: /tmp/agnt_prova_home | Config: .../config | Workspace: .../workspace
```

## R4 — Instância única

**Antes:** dois agentes no mesmo diretório disputavam o `telegram_offset`, o
SQLite e a unidade systemd.

**Depois:** `flock(LOCK_EX|LOCK_NB)` sobre `$AGNT_HOME/.lock`, fd mantido pelo
processo inteiro. `flock` e não arquivo de PID: o kernel solta no exit, inclusive
em `kill -9` — arquivo de PID fica obsoleto e mente.

```
$ ./agnt          # segundo processo, mesmo AGNT_HOME
[Erro] Já existe um agente rodando neste diretório de estado (PID 3303).
       Estado:  /tmp/agnt_prova_home
       Encerre o outro, use outro AGNT_HOME, ou force com AGNT_ALLOW_MULTI=1.
exit do segundo=1
```

## R5 — Unidade systemd

`service_unit_content` virou função pura (testável sem instalar nada):

```ini
KillSignal=SIGTERM
TimeoutStopSec=90        # > prazo de turno + fechamento do banco
StandardOutput=journal
StandardError=journal
LogRateLimitIntervalSec=30s
LogRateLimitBurst=1000
Restart=always
RestartSec=5
StartLimitIntervalSec=300
StartLimitBurst=5
```

`TimeoutStopSec=90` porque o pior shutdown é "terminar o turno corrente";
passando disso o systemd manda `SIGKILL` e voltamos ao estado sujo. O valor está
amarrado ao padrão de `AGNT_TURN_DEADLINE` (600 s) — se o prazo padrão subir
muito, este número precisa acompanhar.

## Dois bugs meus que os testes pegaram

1. **`fmt.ctprintf` + `delete` = `bad free`.** `ctprintf` aloca no *temp*
   allocator; eu liberava no allocator do contexto. Trocado por
   `strings.clone_to_cstring`, que traz dono.
2. **Trava aberta `O_WRONLY`.** O perdedor da corrida precisa **ler** o PID do
   dono para a mensagem dizer quem está rodando; com `WRONLY` o `read` volta
   `EBADF` e o PID saía `0`. Agora `O_RDWR`.

Sem o teste de "segundo dono" o item 2 teria passado: a mensagem sairia sem PID
e ninguém notaria até precisar dela.

## O que continua aberto

- **Sandbox do shell** (item 2.1 do diagnóstico): `run_shell_command` ainda roda
  com os direitos do processo. Falta RFC 003 com detecção de `bwrap` e falha
  fechada, como já decidido em `docs/bubblewrap-decisoes.md`.
- **OAuth headless**: `xdg-open` numa VPS não existe; o fluxo espera callback.
  Precisa de device code ou colar-URL.
- **Rotação de log** além do `LogRateLimit` do journal: é operação, não código.
- Multi-usuário no mesmo host (um diretório de estado por processo já é possível
  com `AGNT_HOME`; falta documentar o Telegram com dois bots).
