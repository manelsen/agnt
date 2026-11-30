# RFC 003 — Sandbox do shell: detecção, perfil e falha fechada

- **Status:** aceito (implementação nesta PR)
- **Data:** 2026-11-30
- **PRD:** `docs/PRD-003-sandbox-do-shell.md`
- **Decide:** as três perguntas de `docs/bubblewrap-decisoes.md`
- **Base:** `arena/fad40ab5-agnt` @ `7f4a274` · 119 testes verdes

---

## 1. Contexto

`run_shell_command` roda `bash -c "<comando>"` com o UID do agente, com rede, e
com leitura de todo o filesystem. Já tem teto de tempo, `cwd` e morte do grupo
de processos (`docs/execucao-shell.md`) — o que resolve **travamento**, não
**raio de dano**. Um comando sugerido por uma página que o modelo leu executa
com os mesmos direitos do processo.

`bwrap` **não está instalado** neste ambiente e `apt` está bloqueado. O que foi
medido (rodada 13) é o mecanismo por baixo dele: user namespaces habilitados
(`max_user_namespaces` = 15734), bind mount dentro do namespace funcionando,
rede do host cortada por `unshare -n`, loopback subindo com `ip link set lo up`.
A camada que falta é a linha de comando do `bwrap`, que é fina e documentada.

## 2. Decisões

### 2.1 Perfil padrão: rede cortada, workspace rw, config ro

```
bwrap
  --unshare-all                    # net, pid, ipc, uts, cgroup, user
  --share-net                      # <- NÃO usado: rede cortada por padrão
  --die-with-parent
  --new-session
  --proc /proc
  --dev /dev
  --ro-bind /usr /usr
  --ro-bind /bin /bin
  --ro-bind /lib /lib
  --ro-bind /lib64 /lib64
  --ro-bind /etc /etc
  --bind   <workspace> /workspace
  --ro-bind <state_root> /agnt
  --chdir /workspace
  --setenv HOME /workspace
  -- bash -c <comando>
```

**Rede:** cortada por padrão (`docs/bubblewrap-decisoes.md`, decisão 1). O agente
faz rede pelo cliente HTTP em processo; a tool de shell que precisa de rede é
exceção e pede `network: true`. Medido: com `--unshare-net` o `curl` devolve
`Temporary failure in name resolution`.

**Escrita:** só o workspace, em `/workspace`. `/agnt` (o diretório de estado) é
**somente leitura**: é onde moram `config/.env` e `oauth.json`. Montar rw daria a
uma tool de shell o poder de reescrever a própria configuração — o sandbox
passaria a depender de um arquivo que o sandbox pode editar.

**`--die-with-parent`:** se o agente morrer, o sandbox morre. Sem isso, um
`sleep 1d` sobrevive ao `systemctl stop` e ninguém o encontra.

**`--new-session`:** o `TIOCSTI` do terminal não pode ser usado para injetar
comandos de volta no pai.

### 2.2 Onde a decisão mora: `sandbox` na configuração, três valores

| valor | comportamento |
|---|---|
| `auto` (padrão) | `bwrap` presente → usa; ausente → **recusa o comando** com mensagem |
| `off` | roda sem sandbox, com aviso na inicialização |
| `required` | exige `bwrap`; ausente → recusa o comando |

`auto` fechando é a recomendação da decisão 3. O escape é `off`, explícito,
**com aviso**: fechar sem saída empurra o usuário para `sudo agnt`, que é pior
que o problema.

Configurável por `AGNT_SHELL_SANDBOX` (env) — mesma via de `AGNT_TURN_DEADLINE`,
e o `--setup` pode gravar no `.env`.

### 2.3 Dependências opcionais dentro do sandbox

O perfil de mounts é **condicional ao que existe** no host: `/lib64` e
`/usr/lib64` podem não existir (Alpine, sistemas 32-bit). Montar caminho
inexistente faz o `bwrap` falhar com erro obscuro; por isso a lista é filtrada
por `os.exists` antes de virar argv.

Isso é testável sem `bwrap`: o argv é dado puro.

### 2.4 Por que a recusa é do comando, não do processo

Se o agente não sobe sem `bwrap`, ele não serve para conversar sobre código sem
executar nada — que é a maioria dos usos. A recusa no **comando** mantém as
outras tools (ler arquivo, memória, web) funcionando e diz exatamente o que
faltou:

```
[Sandbox] run_shell_command recusado: bwrap não encontrado.
          Instale bubblewrap, ou defina AGNT_SHELL_SANDBOX=off (sem isolamento).
```

## 3. Contratos de código

`src/adapters/tools/sandbox.odin`

```odin
Sandbox_Mode :: enum { Auto, Off, Required }

Sandbox_Plan :: struct {
    mode:      Sandbox_Mode,
    bwrap:     string,   // caminho resolvido; "" se ausente
    available: bool,
    reason:    string,   // por que não está disponível
}

Sandbox_Profile :: struct {
    workspace:  string,
    state_root: string,
    network:    bool,
    host_dirs:  []string,  // filtrados por os.exists
}

sandbox_mode_from_env :: proc() -> Sandbox_Mode
sandbox_detect :: proc(mode: Sandbox_Mode) -> Sandbox_Plan
sandbox_build_argv :: proc(plan: Sandbox_Plan, cmd: string, profile: Sandbox_Profile) -> []string
```

`sandbox_build_argv` é função pura (devolve argv alocado): o teste compara a
lista com o perfil esperado sem executar nada.

`run_shell_command` passa a montar o argv via `sandbox_build_argv`; quando o
plano exige e não há `bwrap`, devolve erro acionável em vez de rodar.

## 4. Riscos

| Risco | Mitigação |
|---|---|
| Perfil quebra comando legítimo (ex.: `pip install`) | rede cortada é o padrão; `network: true` por chamada. O erro é explícito (falha de DNS) |
| `--ro-bind /etc` expõe `/etc/shadow`? | `/etc/shadow` é `0640 root:shadow`; o usuário do agente não lê nem fora do sandbox |
| `bwrap` sem user namespaces habilitados | detecção faz `bwrap --version` (não depende de namespace); a falha real aparece no comando, com a saída do bwrap no erro |
| Workspace dentro de caminho inexistente | `--bind` falha; a mensagem vem do bwrap e é devolvida crua |
| `auto` recusando em máquina sem bwrap (macOS/Alpine) | `AGNT_SHELL_SANDBOX=off`, documentado; aviso na inicialização |

## 5. O que fica sem prova

Não há `bwrap` no ambiente e `apt` está bloqueado. O que **é** provado:

- o argv construído (teste de unidade, comparando a lista inteira);
- a decisão de modo por env (teste de unidade);
- a recusa com mensagem, executando o binário com `bwrap` ausente;
- o caminho `off` executando comandos de verdade (é o que roda hoje).

O que **não** é provado aqui: que o perfil de mounts funciona num sistema com
`bwrap` real. A verificação está descrita em `docs/sandbox-shell.md` como
roteiro de 6 comandos para quem tiver a máquina.
