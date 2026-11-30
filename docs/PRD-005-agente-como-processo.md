# PRD — Agente como processo: sessão, agenda e gatilho

**Status:** ativo · **Versão:** 1.0 · **Data:** 2026-11-30
**Base:** `arena/fad40ab5-agnt` @ `b08ce3d` · **RFC:** `docs/RFC-005-agente-como-processo.md`
**Degrau:** 1 de 3 do caminho para "VM por usuário" (`docs/vm-por-usuario.md`)

---

## 1. Problema

O Spark e o Dot vendem uma coisa só, e não é o modelo: **processo em vez de
sessão**. O agente continua trabalhando com o dispositivo desligado porque mora
numa máquina que não é a do usuário.

O Agnt já tem quase tudo o que eles têm — memória em SQLite, tools, MCP, OAuth,
sandbox, prazo de turno, parada limpa — mas **não sobrevive ao restart e não
acorda sozinho**:

| O que falta | Consequência medida |
|---|---|
| histórico em RAM (`session.id` fixo, sem persistência) | `CTRL-C` ou `systemctl restart` = conversa perdida; só os fatos em SQLite sobrevivem |
| nenhum agendador | "me mande o resumo toda segunda" não existe; só há `poll` bloqueante |
| nenhum gatilho externo | outra máquina não tem como acordar o agente |

Medido no ambiente: **RSS 3.904 KB ocioso, 0 ms de CPU em 10 s, boot em 4 ms,
estado em disco de 17 KB**. O agente é barato demais para ficar desligado — o que
custa é ele não ter como trabalhar sozinho.

## 2. Objetivos

1. **A conversa sobrevive ao processo**: reiniciar não perde histórico, e o
   histórico restaurado é **aceito pela API** (tool_calls casados com resultados).
2. **O agente acorda sozinho**: agenda persistida, tolerante a reinício, sem
   disparar duas vezes a mesma tarefa.
3. **Qualquer coisa pode acordá-lo**: webhook local autenticado vira mensagem.
4. Nada disso muda o comportamento de quem só usa o CLI.

### Não-objetivos

- **Multi-tenant e VM por usuário.** São os degraus 2 e 3.
- **Navegador headless** e cofre de credenciais: degrau posterior.
- **Cron com expressão completa** (`*/5 * * * *`, dia da semana, etc.). Aqui é
  intervalo e hora do dia; cron de verdade é outro parser e outro produto.
- **Fila distribuída / retry com backoff.** Uma instância, uma agenda.

## 3. Requisitos

### R1 — Sessão persistida

- `sessions/<id>.json` em `$AGNT_HOME`, com escrita **atômica** (temporário +
  rename) e permissão `0600` — a conversa é dado sensível.
- Salva **no fim de cada turno**, não a cada mensagem (mensagem no meio de um
  turno de tool produz histórico que a API recusa).
- Na partida: carrega se existir; se o arquivo estiver corrompido, **começa
  vazia com aviso** em vez de morrer.
- O histórico carregado passa pela mesma normalização do `trim_history`:
  nenhum `tool_call` sem resultado. Ao truncar carga, corta em fronteira de turno.

### R2 — Agenda

- `schedule.json` em `$AGNT_HOME`, com entradas `{id, prompt, every_seconds |
  at_hhmm, enabled, last_run_unix}`.
- Disparo **recuperado**: se o processo estava desligado na hora marcada, roda na
  partida quando o atraso for menor que `grace` (padrão 1 h).
- **Não duplica**: `last_run_unix` é gravado **antes** de rodar a tarefa.
- Recarrega o arquivo quando `mtime` muda — editar a agenda não exige restart.

### R3 — Gatilho por webhook

- `POST /hook` em `127.0.0.1:AGNT_HOOK_PORT` (padrão 33419), com token em
  `AGNT_HOOK_TOKEN` (obrigatório; sem token, o servidor **não sobe**).
- Corpo = mensagem do usuário. Resposta = resposta do agente (ou 202 quando
  assíncrono).
- Sem token válido: `401`, sem vazar existência de nada.

### R4 — Canal de agenda

- Um `Channel` que devolve a mensagem agendada **uma vez** e depois dorme,
  integrado ao mesmo `agent_loop` (sem segundo laço, sem segundo agente).

## 4. Métricas de aceite

| Requisito | Prova |
|---|---|
| R1 | rodar um turno, matar o processo, subir de novo: o provider recebe o histórico anterior (medido com provider falso que loga o corpo) |
| R1 | arquivo corrompido → aviso e sessão vazia, sem crash |
| R1 | sessão com `tool_call` órfão → normalizada antes de enviar |
| R2 | entrada com `every_seconds` dispara em ≤ 1 s do vencimento |
| R2 | `last_run_unix` gravado antes do disparo: reiniciar no meio não repete |
| R2 | atraso maior que `grace` não dispara (não faz "catch-up" de dias) |
| R3 | `POST /hook` com token → mensagem vira turno; sem token → 401; porta ocupada → aviso e segue |
| R4 | canal de agenda devolve a mensagem uma vez e dorme |

## 5. Ordem de entrega

Um commit por requisito, na ordem R1 → R2 → R3 → R4 → documentação. R1 é o que
destrava os outros: agenda sem histórico persistido só serve para tarefas sem
memória.
