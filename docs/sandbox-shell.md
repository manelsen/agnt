# Sandbox do shell — o que foi provado e o que falta provar

Implementação de `docs/PRD-003-sandbox-do-shell.md` segundo
`docs/RFC-003-sandbox-do-shell.md`. Fecha o item 7 da prioridade de
`docs/DEPLOY.md`, o último de isolamento.

Binário: `odin build src -o:speed` → **1.161.056 B**.
Suíte: **131 testes, 0 falhas, 0 `bad free`**.

---

## A limitação, dita antes dos resultados

**`bwrap` não existe neste ambiente** e `apt` está bloqueado. Tudo aqui foi
provado com o argv e com um `bwrap` de mentira que registra o que recebe. Isso
prova **a construção da linha de comando** e **as decisões de modo**, não que o
perfil de mounts funciona num kernel com `bubblewrap` instalado. O roteiro para
fechar essa lacuna está no fim.

## O que mudou

| | antes | depois |
|---|---|---|
| rede no shell | sempre a do host | cortada; `network: true` só com `AGNT_SHELL_NETWORK=1` |
| escrita | toda a `$HOME` | só o workspace; `memory.db`/`telegram_offset` ficam ro |
| leitura | todo o filesystem | `/usr`, `/bin`, `/sbin`, `/lib`, `/lib64`, `/etc` (ro) + estado (ro); `/tmp` é tmpfs privado |
| config do agente | gravável pelo shell | `/agnt` somente leitura |
| órfão do sandbox | possível | `--die-with-parent` |
| sem `bwrap` | rodava sem isolamento, em silêncio | **recusa o comando** com instrução |

## Provas medidas

### Modo `auto` sem `bwrap` (o caso deste ambiente)

```
[AVISO] bwrap não encontrado no PATH — run_shell_command será RECUSADO (modo auto).
        Instale bubblewrap, ou use AGNT_SHELL_SANDBOX=off para rodar sem isolamento.
```

E o comando, recusado com instrução em vez de rodar cru:

```
=== modo=auto ===
  RECUSADO: [Sandbox] run_shell_command recusado: bwrap não encontrado no PATH.
            Instale bubblewrap, ou defina AGNT_SHELL_SANDBOX=off para rodar SEM isolamento.
            (Com 'off' o comando tem rede e lê toda a sua $HOME.)
```

### Modo `off` — escape explícito, e ele funciona

```
=== modo=off ===
  RODOU: /tmp/agnt_sb_prova_ws
```

### Modo `required` — sem oferecer a saída

```
=== modo=required ===
  RECUSADO: [Sandbox] run_shell_command recusado: modo 'required' e bwrap não encontrado no PATH.
            Instale bubblewrap (ou ajuste AGNT_SHELL_SANDBOX=auto).
```

`required` **não** sugere `off`: sugerir desligar o sandbox contradiria a
configuração de quem administra.

### O argv real entregue ao `bwrap` (capturado por um `bwrap` de mentira)

```
--unshare-all
--die-with-parent
--new-session
--proc /proc
--dev /dev
--ro-bind /usr /usr
--ro-bind /bin /bin
--ro-bind /sbin /sbin
--ro-bind /lib /lib
--ro-bind /lib64 /lib64
--ro-bind /etc /etc
--bind /tmp/agnt_sb_prova_ws /workspace
--chdir /workspace
--setenv HOME /workspace
--ro-bind /tmp/agnt_prova_home /agnt
-- bash -c "echo dentro-do-sandbox; pwd"
```

Sem `--share-net`: rede cortada. E o comando chegou ao `--` sem interpolação —
`echo` foi executado, `pwd` devolveu `/tmp/agnt_sb_prova_ws`.

## Quatro bugs que só apareceram executando

1. **`delete` em literal → segfault.** `sandbox_detect` guardava
   `"bwrap não encontrado no PATH"` (literal estático) e o `destroy` dava
   `delete`. O compilador não ajuda: `string` não carrega informação de dono.
   Agora `strings.clone` no ponto onde é criado, com o porquê no comentário.
2. **Argumento vazio no argv.** `make([]string, len(inner) + 2)` com só `+1`
   preenchido. O `bwrap` de mentira usou `$#` e mostrou **41** argumentos onde
   deveriam ser 40. Corrigido para `+1`, com teste de regressão.
3. **Teste antigo quebrado pela falha fechada.** `test_shell_respeita_workspace`
   montava `Workspace_Tool_Data` à mão; com o campo `sandbox` zerado, o modo
   virava `Auto` e o comando era recusado. O teste agora diz `mode = .Off`
   explicitamente — e o comportamento novo é o correto.
4. **Caminho inexistente no perfil.** `--ro-bind /lib64` num Alpine faz o
   `bwrap` falhar com erro obscuro. A lista é filtrada por `os.exists`, com
   teste.

## Testes (13 novos em `tests/sandbox_test.odin`)

| Teste | Garante |
|---|---|
| `test_sandbox_mode_padrao_e_auto` | padrão é `auto` |
| `test_sandbox_mode_le_os_tres_valores` | `off`/`required`/`auto` |
| `test_sandbox_mode_valor_lixo_cai_em_auto` | typo não desliga o sandbox em silêncio |
| `test_sandbox_argv_corta_rede_por_padrao` | `--unshare-all` sim, `--share-net` não |
| `test_sandbox_argv_rede_sob_pedido` | `network: true` → `--share-net`; `/run/systemd/resolve` quando existe |
| `test_sandbox_argv_tmp_privado_e_estado_do_workspace_ro` | `/tmp` privado e estado do workspace ro |
| `test_sandbox_argv_monta_workspace_rw_e_estado_ro` | bind rw só no workspace; `/agnt` ro; `HOME=/workspace`; comando depois de `--` |
| `test_sandbox_argv_nao_monta_diretorio_inexistente` | filtro por existência |
| `test_sandbox_argv_omite_estado_quando_dentro_do_workspace` | sem bind conflitante |
| `test_sandbox_argv_nao_tem_argumento_vazio` | regressão do `+2` |
| `test_sandbox_recusa_diz_o_que_fazer` | causa + saída na mensagem |
| `test_sandbox_modo_required_nao_oferece_escape` | `required` não sugere `off` |
| `test_sandbox_modo_off_nao_tem_mensagem_de_recusa` | `off` roda |

## Roteiro para provar num sistema com `bwrap` real

Seis comandos, com o binário já compilado e `bwrap` instalado:

```bash
# 1. sandbox ativo e comando roda
AGNT_SHELL_SANDBOX=auto ./agnt          # boot deve dizer "[Sandbox] ... isolado por /usr/bin/bwrap"

# 2. estado é somente leitura (deve FALHAR)
echo '# teste' >> /agnt/config/.env     # dentro de um run_shell_command

# 3. workspace é gravável (deve funcionar)
touch /workspace/prova.txt              # dentro de um run_shell_command

# 4. rede cortada (deve falhar com DNS)
curl -sS https://api.github.com        # dentro de um run_shell_command

# 5. rede sob pedido (boot com AGNT_SHELL_NETWORK=1)
                                      # "network": true → 200

# 6. $HOME real não é visível
ls ~/.ssh                              # deve dar "No such file or directory"
```

O que ainda **não** tem prova automatizada: 2 a 6 num kernel com `bwrap`. Ficam
como roteiro até haver uma máquina de CI com `bubblewrap` instalado — o teste de
argv cobre a construção, não o efeito do kernel.

## O que continua aberto

- **OAuth headless** (item 8 do `DEPLOY.md`): `xdg-open` em VPS não existe. É
  fluxo de UI, não de isolamento, e precisa de decisão de produto (device code
  ou colar-URL).
- **Sandbox para MCP stdio**: `mcp.json` é execução de código por definição —
  o usuário escolhe o comando. Isolar isso é outro produto.
- **Prova em kernel com `bwrap`**: roteiro acima.
