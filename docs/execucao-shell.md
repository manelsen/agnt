# Execução de shell: antes e depois

`run_shell_command` deixava três buracos abertos, todos medidos antes de
qualquer mudança (rodada 21) e remedidos depois (rodada 22). Este documento
registra os números, a causa e o que ainda não está coberto.

| Sintoma | Antes (medido) | Depois (medido) |
|---|---|---|
| Diretório de trabalho | `pwd` → `/` | `pwd` → `/tmp/agnt_ws_prova` (o workspace) |
| Comando longo sem teto | `sleep 30` → **30,007996 s**, `success=true` | teto de 1 s → **1,0019 s**, `[Timeout: interrompido após 1s]` |
| Processo órfão | `sh -c 'sleep 60 & wait'` com o pai morto: `sleep` seguia vivo (pid 1971, estado `S`) | `pgrep -af '^sleep (30\|300)$'` → `NENHUM` |

## Causa

```odin
// antes
desc := os.Process_Desc {
    command = []string{"bash", "-c", cmd},   // sem working_dir
}
proc_handle, err := os.process_start(desc)
status, werr := os.process_wait(proc_handle) // sem timeout: espera eterna
// em erro: os.process_kill(proc_handle.pid)  // mata só o pid, não o grupo
```

O `working_dir` vazio fazia o `bash` herdar o cwd do agente — em produção,
`/`. `process_wait` sem timeout bloqueava a tool até o comando terminar.
`process_kill(pid)` só alcança o processo nomeado, então qualquer filho em
background sobrevivia.

## Correção

`src/adapters/tools/execution.odin`:

1. **`working_dir`** — o `Process_Desc` recebe o workspace da tool
   (`Workspace_Tool_Data`, criado por `make_execution_tools(workspace_path)`).
2. **`timeout_seconds`** — parâmetro novo no JSON Schema, com padrão
   `Shell_Timeout = 60 s` e teto de saída `Shell_Max_Output = 256 KiB`.
3. **`setsid` + morte do grupo** — o comando roda como

   ```
   sh -c 'exec setsid bash -c "$1"' agnt-shell <comando>
   ```

   O `exec` faz o `setsid` virar o processo observado, e o `setsid` cria uma
   sessão/grupo novos com pgid = pid. No estouro do prazo,
   `linux.kill(-pgid, .SIGKILL)` derruba o grupo inteiro; se o `-pgid` falhar,
   há fallback no pid isolado; depois `process_wait(..., 2 s)` recolhe o zumbi.
4. **Leitor em thread separada** — um `Output_Collector` drena o pipe enquanto
   o processo roda, para que um comando tagarela não encha o buffer do pipe e
   trave os dois lados.

O resultado volta como `success=true` com aviso no texto
(`[Timeout: interrompido após 1s]` ou `[Exit Code: N]`), não como erro de tool:
o modelo precisa ver a saída parcial para decidir o próximo passo.

## Provas

`tests/execution_test.odin` (7 testes, todos com `bash` de verdade; os tempos
são medidos, não simulados):

| Teste | O que garante |
|---|---|
| `test_shell_timeout_interrompe_comando_longo` | `sleep 30` com teto de 1 s volta em < 5 s e traz o aviso |
| `test_shell_timeout_mata_o_grupo_inteiro` | nenhum `^sleep 300$` sobra depois do timeout |
| `test_shell_respeita_workspace` | `pwd` devolve o workspace passado à tool |
| `test_shell_sem_timeout_usa_o_padrao` | sem `timeout_seconds`, o padrão é 60 s |
| `test_shell_capta_stdout_e_stderr_juntos` | stdout e stderr caem no mesmo buffer, na ordem |
| `test_shell_exit_code_aparece` | `exit 3` aparece como `[Exit Code: 3]` |
| `test_shell_comando_vazio` | comando vazio é rejeitado, não trava |

Suíte completa: **104 testes, 0 falhas, 0 `bad free`**.

Prova com `make_execution_tools("/tmp/agnt_ws_prova")`, exatamente o caminho que
`src/main.odin` usa:

```
[1] pwd                -> "/tmp/agnt_ws_prova"
[2] sleep 30 (teto 1s) -> success=true  saída="\n[Timeout: interrompido após 1s]"
[3] órfãos             -> "NENHUM"
```

## Duas armadilhas encontradas no caminho

Registradas porque vão reaparecer em qualquer teste de shell escrito aqui:

1. **`fmt` trata `{` como placeholder.** Montar o JSON do modelo com
   `fmt.aprintf(`{"command":%q}`, cmd)` produz
   `%!(MISSING CLOSE BRACE)command"...` e a tool devolve erro em
   microssegundos. Use `{{` e `}}`.
2. **`pgrep -f` casa com o próprio `pgrep`.** O comando de verificação roda
   dentro de um `bash -c "<texto>"`, então `pgrep -f 'sleep 300'` casa com o
   wrapper e acusa órfão inexistente. Ancore o padrão: `^sleep 300$`.

## O que ainda não está coberto

O timeout resolve o *travamento*, não o *confinamento*. Continua valendo o que
está em `docs/bubblewrap-decisoes.md`: mesmo com teto de tempo, o comando tem
rede e lê arquivos fora do workspace. Também seguem abertos, na ordem sugerida
de `docs/DEPLOY.md`:

- teto agregado de saída por turno (hoje cada tool tem 256 KiB, mas 10 tools
  somam 2,5 MiB no contexto);
- deadline por turno, não por comando: 40 comandos de 59 s ainda somam 40 min;
- SIGTERM limpo antes do SIGKILL, para o comando poder gravar o que estava
  fazendo;
- detecção de `bwrap` com aviso, em vez de sandbox silenciosamente ausente.
