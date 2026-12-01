# Agente como processo — o que foi entregue, com prova

Implementação do degrau 1 de `docs/PRD-005-agente-como-processo.md`, segundo
`docs/RFC-005-agente-como-processo.md`. Degrau 2 (micro-VM por usuário) e
degrau 3 (navegador headless + cofre de credenciais) **não** estão aqui.

Binário: `odin build src -o:speed` → **1.259.832 B** (era 1.180.392 B; +78 KB
para sessão, agenda e webhook).

Suíte: **170 testes, 0 falhas** (eram 153; +17 nesta rodada). `odin build src -vet`
e `odin check src` limpos.

`docs/RFC-005-agente-como-processo.md` registra as decisões e as alternativas
rejeitadas; este documento registra **o que roda e o que foi medido**.

---

## O que mudou, em uma frase

O agente deixou de viver só enquanto havia alguém digitando: a conversa
sobrevive ao reinício, uma agenda pode acordá-lo, e um `POST` local autenticado
também. Sem segundo laço de agente — o mesmo `agent_loop` consome as três fontes.

---

## R1 — Sessão persistida (`session.json`)

**Antes:** `session.id = "default-cli-session"` e o histórico vivia em RAM.
`systemctl restart` apagava a conversa; só os fatos em SQLite sobreviviam.

**Depois:** `session_save` grava `$AGNT_HOME/session.json` ao **fim do turno**
(temporário `0600` + `rename` atômico). Na partida, `session_load` retoma; o
prefixo inválido de um turno interrompido (`assistant` com `tool_calls` sem os
`tool` correspondentes) é **descartado** por `session_valid_prefix`, porque é
exatamente esse histórico que a API recusa no envio seguinte.

Prova com o binário real, provedor apontado para uma porta morta:

```
$ AGNT_HOME=/tmp/h2 ./agnt            # POST /hook com o texto, turno falha, sai
$ ls -l /tmp/h2/session.json
-rw------- 1 user user 108 session.json
$ python3 -c "import json;print([m['role'] for m in json.load(open('/tmp/h2/session.json'))['messages']])"
['user', 'assistant']
$ AGNT_HOME=/tmp/h2 ./agnt
[Sessão] 2 mensagem(ns) restaurada(s) de /tmp/h2/session.json
[Sessão] retomando conversa anterior (2 mensagens).
```

Permissão `600` é conferida no `stat` acima: a conversa é dado sensível.

---

## R2 — Agenda (`schedule.json`)

Formato (editável à mão, recarregado sem reiniciar — o canal compara o `mtime`):

```json
{"jobs": [
  {"id": "relatorio", "prompt": "manda o resumo", "every_seconds": 3600, "enabled": true},
  {"id": "manha", "prompt": "bom dia", "at_hhmm": "09:00", "enabled": true}
]}
```

- `every_seconds` usa o relógio **monotônico** do processo: mudar a hora do
  sistema não dispara nem pula intervalo.
- `at_hhmm` é comparado no **fuso local** (`core:time/timezone`), uma vez por dia.
- **Recuperação com janela** (`grace`, padrão 3600 s): se o último disparo está
  atrasado demais, a tarefa **não** roda em rajada; o pulo é registrado no log
  com o motivo. `last_run_unix` é gravado **antes** de rodar, então um `kill -9`
  no meio da tarefa não a repete no próximo boot.
- Entrada inválida (sem `prompt`, sem intervalo, `HH:MM` impossível) é **pulada
  com aviso**, não derruba as outras.

Prova com o binário real, tarefa de 1 h com `last_run_unix` de 1 h e 1 min atrás:

```
[Agenda] 1 tarefa(s) carregada(s).
[Agenda] disparando 'relatorio'
[Core] Nova msg: manda o relatorio
...
$ cat /tmp/h4/schedule.json
{"jobs":[{"id":"relatorio","prompt":"manda o relatorio","enabled":true,
          "every_seconds":3600,"last_run_unix":1796077052}]}
```

E com atraso de 3 dias, a tarefa **não** dispara:

```
[Agenda] 'relatorio' não disparou: atraso_unix 259200s excede intervalo 3600s + janela 3600s
```

---

## R3 — Webhook local autenticado (`POST /hook`)

`AGNT_HOOK_TOKEN` é **obrigatório**. Sem token o servidor **não sobe**:

```
[Webhook] AGNT_HOOK_TOKEN não definido; servidor de gatilho desligado.
          Sem token, um endpoint local vira shell remoto: corpo → tool call → shell.
```

Com token, escuta só em `127.0.0.1:33419` (`AGNT_HOOK_PORT` muda a porta),
compara o token em tempo constante (`Authorization: Bearer …` ou
`X-Agnt-Token: …`), responde `202` e enfileira — o cliente não fica preso por um
turno de 10 minutos. Fila limitada a 16: cheia, responde `429`.

Prova com `curl` contra o binário real:

| requisição | resposta |
|---|---|
| `POST /hook` sem token | `401` |
| `POST /hook` com token errado | `401` |
| `POST /outro` | `404` |
| `GET /hook` | `404` |
| `POST /hook` com `Bearer s3cret` e corpo | `202 {"status":"queued"}` |
| `POST /hook` com token e corpo vazio | `400` |

E o efeito no laço, na mesma execução:

```
[Webhook] mensagem enfileirada (15 bytes)
[Webhook] nova mensagem.
[Core] Nova msg: me diz as horas
```

---

## R4 — Um laço, não dois

`make_schedule_channel(state_root, canal_do_usuário)` **envolve** o canal
escolhido (CLI ou Telegram). O `poll` devolve, nesta ordem de prioridade:
webhook → tarefa vencida → mensagem do usuário. Quando não há nada, dorme 1 s.

Dois detalhes que a execução encontrou:

1. **CLI bloqueando em `stdin`.** Se o canal emprestado fosse consultado
   diretamente, uma tarefa nunca dispararia sem alguém digitar. A entrada do
   usuário é lida numa thread e enfileirada; a espera do laço passa a ser nossa.
2. **`Ctrl-D` sumindo.** Com a thread lendo, um `EOF` no `stdin` não chegaria
   mais ao laço e o agente ficaria vivo para sempre esperando a agenda. O canal
   propaga `is_closed` do canal emprestado.

Prova: as duas execuções acima encerraram com `Canal encerrado` no `EOF` e a
tarefa disparou **sem** ninguém digitar.

---

## Testes novos (17)

`tests/schedule_channel_test.odin`:

- sessão: ida e volta com aspas/quebra de linha/barra; `tool_calls` e
  `tool_call_id` preservados; arquivo ausente não é erro; arquivo corrompido
  devolve sessão vazia (perder a conversa é ruim, não subir é pior);
  `session_valid_prefix` corta turno de tool incompleto;
- agenda: carga pula entradas inválidas sem derrubar as válidas; intervalo
  vencido dispara e 10 min não; janela de recuperação barra atraso excessivo
  com motivo; job desligado nunca roda; `schedule_mark_ran` persiste e preserva
  o `prompt`; `parse_hhmm` recusa `25:00` e texto;
- webhook: comparação de token estrita (prefixo não vale); extração dos dois
  headers; fila FIFO; **sem token não sobe**;
- canal: tarefa vencida sai como mensagem `user` e `last_run_unix` avança;
  agenda vazia não inventa mensagem.

---

## O que ficou sem prova

- **Retomada com provedor de verdade.** A prova acima usou provedor morto: o que
  está verificado é que a mensagem e o `assistant` de erro voltam ao contexto.
  Uma conversa de 3 turnos com tool calls reais não foi executada (sem chave).
- **Tarefa agendada sobrevivendo a um `kill -9` no meio do turno.** O desenho
  (marcar antes de rodar) está testado em unidade; não houve teste destrutivo
  com o binário.
- **`at_hhmm` no fuso local.** O caminho `timezone.region_load("local")` foi
  exercitado no boot (sem aviso de fuso indisponível), mas nenhum teste esperou
  o minuto do dia virar. Sem `TZ` de verdade no sandbox, seria teatro.
- **Telegram como canal emprestado.** O caminho CLI foi exercitado; com Telegram
  o `poll` é remoto e a thread é a mesma, mas não há bot configurado aqui.
- **Concorrência sob carga.** Duas fontes simultâneas (webhook e agenda no mesmo
  segundo) não foram estressadas; há `Mutex` nas duas filas, sem teste de
  corrida.

---

## Como usar

```sh
# agenda (opcional)
cat > ~/.agnt/schedule.json <<'EOF'
{"jobs": [{"id": "resumo", "prompt": "resume o dia", "every_seconds": 86400, "enabled": true}]}
EOF

# gatilho (opcional; sem token, o servidor não sobe)
export AGNT_HOOK_TOKEN="$(head -c 24 /dev/urandom | base64)"
curl -X POST -H "X-Agnt-Token: $AGNT_HOOK_TOKEN" \
     --data 'o CI do repo X quebrou: investigue' http://127.0.0.1:33419/hook
```

Se o agente roda como serviço systemd, ponha `AGNT_HOOK_TOKEN` em
`~/.agnt/config/.env` (`EnvironmentFile` já está no unit).

---

# Rodada 29 — o que a execução desmentiu

A rodada 28 entregou o desenho. Ao **executar**, apareceram quatro defeitos que
nenhum teste daquela rodada pegava — e um deles era grave: a resposta de uma
tarefa agendada sumia.

Binário: **1.264.160 B** (era 1.259.832 B). Suíte: **178 testes** (eram 170) e
**7,6 s** (era 66 s).

## 1. Resposta de tarefa agendada engolida (grave)

`agnt_util.stream_displayed` é uma flag **global** com semântica de "o texto já
saiu na tela; o canal não precisa imprimir de novo". O `send` do CLI a consumia
(`take_stream_displayed`) sem verificar se **ele** havia exibido o streaming.

Em modo daemon (sem ninguém no terminal), quem envia primeiro é a agenda. O CLI
consumia a flag, imprimia linha em branco e a resposta do turno agendado
desaparecia — depois de o turno ter rodado e os tokens terem sido gastos.

```
# antes da correção
[Agenda] disparando 'r'
                                    <- a resposta existia e não saía
```

**Correção:** `make_cli_channel(prompt, shows_streaming)`; o CLI só consome a
flag quando é ele quem streamou. Teste de regressão:
`test_cli_send_consumes_stream_flag_only_when_it_streamed`.

## 2. `bad free` por troca de dono entre threads

A thread leitora (entrada do usuário) roda com `runtime.default_context()`, ou
seja, com **alocador diferente** do processo. Mensagem alocada nela e liberada no
laço é o mesmo defeito que o runner pega como `bad free` — e, em produção,
quebraria com alocador com estado (arena/`tracking_allocator`).

Medido, não deduzido (`tests/allocator_thread_test.odin`):

```
[teste] alocador do teste:      proc=…0x5572E2DA3500 data=0x5572FFECE418
[teste] alocador da thread:     proc=…0x5572E2D475A0 data=0x0
```

**Correção:** `start_inherited_thread` cria a thread com `init_context = context`,
herdando o alocador do processo. Vale para a leitora, o log e o webhook.

## 3. Filas: pressão de volta em vez de descarte

A fila de entrada (16) **descartava** mensagem quando cheia, e a leitora girava
sem dormir num canal "falante" como o Telegram (log de "Fila cheia" em rajada,
visível na execução). Agora a leitora confere espaço **antes** de chamar `poll`
(um produtor, um consumidor: não se perde nada), dorme 200 ms sob pressão e
avisa uma vez só.

## 4. Vazamentos e threads órfãs

- `schedule_job_due` aloca o motivo do pulo para o chamador; o canal não liberava
  — e a agenda é conferida a cada segundo.
- `destroy` do canal fazia `free(s)` sem liberar `state_root`, fila e jobs, e
  **não esperava as threads**: uma leitora viva seguiria chamando `poll` num canal
  já liberado.
- O log da resposta ganhou `flush` no encerramento (até 2 s): sem ele, a última
  resposta da agenda se perdia ao sair.

Também: `have_fallback` passou a olhar `poll != nil` (canal sem estado próprio e
`data == nil` era tratado como "sem canal"), e o aviso de `at_hhmm` inválido
deixou de repetir a cada gravação da agenda (`schedule_load_with(…, warn=false)`).

## Provas novas com o binário

| O que | Como | Resultado |
|---|---|---|
| R1 restart com provedor **real** | servidor HTTP local + `agent_loop` em dois "processos" (`tests/session_restart_test.odin`) | payload do 2º turno traz a conversa do 1º |
| R2 `kill -9` no meio do turno | `kill -9` no disparo, reinício | tarefa **não** repete: `last_run_unix` já estava gravado |
| R1 rabo inválido no boot | `session.json` com `assistant(2 tool_calls)` e só 1 resultado | `[Sessão] 2 mensagem(ns) incompleta(s) descartada(s) na carga.` |
| R3 porta ocupada | `bind` prévio na 33419 | `não consegui abrir … (Address_In_Use); seguindo sem gatilho.` |
| R3 header/token | `curl` com header no meio da lista, `bearer` minúsculo, 1 char errado | `202`, `202`, `401` |
| R2 entrada inválida | `at_hhmm: "25:99"` | aviso **uma vez**, as outras entradas rodam |
| R4 daemon | tarefa agendada sem canal de gente | `[Resposta] …` no log (antes: sumia) |

## O que continua sem prova

- **`kill -9` no meio da escrita do `session.json`**: a escrita atômica
  (temporário + `rename`) é o argumento; não houve teste de interrupção no
  instante exato.
- **`at_hhmm` virando o minuto** com fuso de verdade: o sandbox é `Etc/UTC` e o
  teste esperaria até 24 h.
- **Telegram real**: a leitora e o `poll` remoto não foram exercitados com bot.

---

# Rodada 30 — refatoração das duplicações que a rodada 29 expôs

Sem mudança de comportamento pretendida; duas consolidações e um bug pequeno que
a consolidação **revelou**.

| Antes | Depois |
|---|---|
| `json_escape_utf8` em `channels/telegram.odin`, `json_escape_utf8` em `providers/compatible.odin`, `json_escape_session` em `agnt_core/session_store.odin`, e uma cópia em `agnt_core/schedule.odin` | uma função, `agnt_util.json_escape` |
| "fronteira de turno" implementada duas vezes (`trim_history` no agente, `session_valid_prefix` na carga) | `session_cut_frontier`, uma só |

## Por que essas duas

Não é estética. As quatro cópias do escape já tinham **divergido nos
comentários** — o primeiro passo da divergência de comportamento. A próxima
divergência seria num caso de escape (barra invertida, controle), onde o
resultado não é "feio": é JSON inválido e requisição recusada pelo provedor.

A fronteira de turno é a regra que, quando erra, produz histórico inválido para a
API (400) ou um `tool` sem o `assistant` que o declarou. Ter duas implementações
da mesma regra é ter duas chances de errar de formas diferentes.

## Bug encontrado pela consolidação

`session_cut_frontier` devolvia o **índice de entrada** quando ele passava do fim
do array. O `trim_history` nunca chamava assim (só com `start < len`), mas a
função é pública e o resultado era usado para fatiar: índice 99 num array de 4
mensagens. Agora entra com `clamp(start, 0, len(msgs))` — o teste que falhou está
em `tests/refactor_test.odin`.

## Testes (6 novos, 184 no total)

- tabela de casos do escape (aspas, barra, `\n \t \r \b \f`, controle `\x01`,
  DEL, UTF-8 intacto);
- **ida e volta pelo parser**: o texto escapado, embutido numa string JSON, tem
  que ser aceito por `json.parse` e voltar idêntico — é o teste que pega escape
  esquecido;
- sessão com aspas/barra/quebra de linha grava e volta;
- `session_cut_frontier` avançando sobre turno de tool, parando em fronteira
  limpa, pulando `.Tool` órfã e tratando índice fora do array;
- `trim_history` deixa um histórico que começa em fronteira válida e preserva o
  fim.

## Números

- `-o:speed`: 1.264.160 → **1.259.888 B** (−4.272 B)
- `src.bin` (`-vet`): 1.876.304 → **1.871.528 B** (−4.776 B)
- suíte: 184 testes em 6,5 s; zero `bad free`, zero vazamento nos arquivos novos.

Prova com o binário: agenda com `prompt` contendo `"aspas"` e `\ barra` dispara e
regrava o arquivo com os escapes certos, e a mensagem chega ao laço com o texto
original.
