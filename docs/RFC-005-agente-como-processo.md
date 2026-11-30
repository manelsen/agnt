# RFC 005 — Sessão persistida, agenda e gatilho

- **Status:** aceito (implementação nesta PR)
- **Data:** 2026-11-30
- **PRD:** `docs/PRD-005-agente-como-processo.md`
- **Base:** `arena/fad40ab5-agnt` @ `b08ce3d` · 153 testes verdes

---

## 1. Contexto técnico

O laço é único e bloqueante em `agent_loop`:

```
for {
    msg ← channel.poll           // bloqueia esperando gente
    trim_history
    for { provider.complete; run_tool_calls; ... }
}
```

Três fatos do código atual decidem o desenho:

1. **A sessão é `agnt_types.Session`** (`id`, `messages`, `metadata`) e vive em
   RAM. `main.odin` cria com `id = "default-cli-session"`.
2. **O provedor re-serializa o histórico a cada turno**
   (`compatible.odin`). Ele espera `tool_calls` em mensagens `assistant` e
   `tool_call_id` em mensagens `tool` — qualquer histórico restaurado tem que
   satisfazer isso, senão a API responde 400.
3. **`trim_history` já sabe o que é fronteira de turno**: ele avança o corte
   enquanto a mensagem for `.Tool` ou tiver `tool_calls`. Essa lógica é o que a
   carga precisa reusar.

## 2. Decisões

### 2.1 JSON próprio em vez de `json.marshal`

**A. `json.marshal` com structs espelho.** Menos código. Contra: o `Message`
tem `time.Time` e enums; escrever tags para tudo e manter dois espelhos
sincronizados é onde nascem os bugs silenciosos (campo novo no `Message`, esquecido
no espelho, perdido na primeira gravação).

**B. Writer/reader à mão, como o provedor já faz.** O código já tem
`json_escape_utf8` e o padrão de escrita manual no provider. Contra: 150 linhas.

**Escolhido B.** A serialização da sessão é o que garante que o histórico
**volta idêntico**, e o teste de aceite é justamente "o que o provedor recebe
depois do restart é o mesmo de antes". Um espelho de struct esconde divergência;
escrita manual é auditável linha a linha.

### 2.2 Quando salvar: fim de turno, não a cada mensagem

Salvar no meio de um turno de tool grava `assistant(tool_calls)` sem os `tool`
correspondentes. Se o processo morrer ali, o próximo boot envia histórico que a
API recusa — trocaríamos "perdeu a conversa" por "não sobe". Fim de turno é o
único ponto com histórico consistente por construção.

Custo aceito: um crash no meio de um turno perde **aquele turno**, não a conversa.

### 2.3 Normalização na carga

O arquivo é escrito por nós, mas pode chegar de versão antiga, edição manual ou
cópia parcial. `session_normalize` aplica a mesma regra do `trim_history`:

- percorre as mensagens; se uma `assistant` tem `tool_calls`, exige que as
  seguintes cubram **todos** os ids;
- mensagem `.Tool` sem `assistant` anterior correspondente é descartada;
- o corte final cai sempre em fronteira de turno.

Isso é testável sem rede: dado um vetor de mensagens, a saída tem que casar.

### 2.4 Agenda: recuperação com janela, não catch-up

Se o processo ficou 3 dias desligado, uma tarefa diária tem 3 execuções
pendentes. Rodar todas é errado (o usuário não quer 3 resumos) e não rodar
nenhuma é decepcionante.

**Escolhido:** dispara **uma vez** se o atraso for menor que `grace`
(padrão 3600 s) e marca como executada de qualquer forma. Atraso maior que
`grace` é tratado como "perdeu a janela" e só registra no log.

`last_run_unix` é gravado **antes** de rodar, com escrita atômica. Se o processo
morrer durante a tarefa, ela não repete no próximo boot — repetir uma ação
externa (enviar email, commitar) é pior que pular uma.

### 2.5 Formato do agendamento

```json
{
  "jobs": [
    {"id": "resumo-manha", "prompt": "Resuma o que aconteceu ontem",
     "at_hhmm": "09:00", "enabled": true, "last_run_unix": 0},
    {"id": "vigia", "prompt": "Cheque o relatório",
     "every_seconds": 1800, "enabled": true, "last_run_unix": 0}
  ]
}
```

`at_hhmm` compara com a hora local em resolução de minuto; `every_seconds` com o
relógio monotônico. Os dois são suficientes para "toda manhã" e "a cada meia
hora" — que é o que o usuário pede de um agente doméstico. Cron completo fica
para quando alguém pedir.

**Relógio:** `every_seconds` usa `time.tick`/`time.now` monotônico; `at_hhmm`
precisa de hora de parede (`time.now()` convertido). Mudança de fuso ou horário
de verão pode adiantar/atrasar uma execução — documentado, não corrigido: exigir
banco de fusos é outro projeto.

### 2.6 Webhook: token obrigatório, sem token não sobe

Um endpoint sem autenticação numa VM é um shell remoto disfarçado: o corpo vira
mensagem, a mensagem vira tool call, a tool call vira `run_shell_command`.

**Escolhido:** `AGNT_HOOK_TOKEN` é obrigatório. Sem ele, o servidor **não abre a
porta** e avisa no boot. Comparação em tempo constante (não vaza prefixo por
timing). Porta em `AGNT_HOOK_PORT`, padrão 33419, sempre em `127.0.0.1`.

Ficar em loopback é decisão de segurança: expor na internet exige TLS e rate
limit, que não cabem aqui. Quem precisa de acesso remoto usa túnel SSH — e isso
está documentado.

**Resposta:** o webhook não bloqueia esperando o turno. Ele enfileira a mensagem
e responde `202 Accepted` com o id do job. O resultado sai no log e no canal.
Isso evita que um cliente HTTP com timeout de 30 s fique preso num turno de
10 min (o que já é possível pelo `AGNT_TURN_DEADLINE`).

### 2.7 Um laço, não dois

A agenda **é um canal**: `Channel` com `poll` que devolve a mensagem vencida ou
dorme. `agent_loop` não muda de forma (só ganha um `send` para onde empurrar).

Alternativa rejeitada: thread separada chamando `agent_loop` de novo. Dois laços
sobre a mesma `Session` é corrida de dados garantida — `trim_history` e o
`append` de mensagens não são thread-safe.

Consequência aceita: uma tarefa agendada espera o turno anterior terminar. Para
um agente doméstico, é o comportamento certo (não queremos dois turnos
escrevendo na mesma conversa).

### 2.8 Onde o webhook e o agendador ficam

| Peça | Arquivo | Por quê |
|---|---|---|
| sessão | `agnt_core/session_store.odin` | mexe nos tipos, não em transporte |
| normalização | idem | regra de negócio, testável puro |
| agenda | `agnt_core/schedule.odin` | parser + cálculo de vencimento puros |
| webhook | `agnt_core/webhook.odin` | `core:net` já é usado no OAuth |
| canal | `agnt_core/schedule_channel.odin` | implementa `agnt_ports.Channel` |

## 3. Contratos

```odin
// armazenamento
session_store_path :: proc(state_root: string) -> string
session_save :: proc(s: ^agnt_types.Session, state_root: string) -> bool
session_load :: proc(state_root: string) -> (agnt_types.Session, bool)
session_normalize :: proc(msgs: []agnt_types.Message) -> int   // devolve o corte

// agenda
Schedule_Job :: struct { id, prompt: string, every_seconds: int, at_hhmm_minutes: int, enabled: bool, last_run_unix: i64 }
schedule_load :: proc(state_root: string) -> []Schedule_Job
schedule_job_due :: proc(job: ^Schedule_Job, now: i64, monotonic_now: i64, grace: i64) -> (due: bool, reason: string)

// webhook
webhook_start :: proc(port: int, token: string) -> (ok: bool)
```

## 4. Riscos

| Risco | Mitigação |
|---|---|
| Sessão cresce sem limite | `trim_history` roda na carga também; arquivo continua pequeno |
| Arquivo de sessão com segredo | `0600`, no diretório de estado (já `AGNT_HOME`) |
| Webhook usado para injeção de prompt | token obrigatório, loopback, e o dano continua limitado pelo sandbox do shell |
| Agenda dispara tarefa caríssima sem ninguém olhando | prazo de turno (`AGNT_TURN_DEADLINE`) e orçamento de contexto valem para turno agendado igual |
| Duas instâncias disputando agenda | já resolvido pela trava de instância (RFC 002, R4) |

## 5. O que fica sem prova

- **Webhook atrás de túnel SSH**: só o caminho loopback é testado.
- **Horário de verão** em `at_hhmm`.
- **Sobreviver a `kill -9` no meio da gravação da sessão**: a escrita atômica
  (temporário + rename) dá a garantia, e o teste corrompe o arquivo de propósito
  para exercitar o caminho de recuperação.
