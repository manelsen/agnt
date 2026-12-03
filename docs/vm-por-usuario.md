# VM por usuário — os três degraus, e por que o primeiro vem primeiro

> **Nota (2026-12):** medição histórica. O build estático
> atual não depende de `libsqlite3`; veja `docs/build-estatico.md`.


**Status:** plano ativo · **Data:** 2026-11-28
**Degrau 1:** entregue — `docs/PRD-005-agente-como-processo.md` →
`docs/agente-como-processo.md`
**Degraus 2 e 3:** não implementados, **não medidos neste ambiente**

---

## 1. O destino

Um agente que é um processo, não uma sessão: mora numa máquina que não é a do
usuário, sobrevive ao fechamento do notebook e acorda sozinho.

"VM por usuário" aqui não é cloud-init nem Terraform. É a pergunta prática: **o
que separa o estado de dois usuários, e quanto isso custa por usuário?** Três
respostas possíveis, em ordem crescente de custo e de isolamento.

## 2. Os três degraus

| degrau | o que isola | o que separa dois usuários | custo medido/referência |
|---|---|---|---|
| **1 — processo** | nada além do SO | diretório (`AGNT_HOME`) + `flock` | **4.340 KB RSS**, 0 CPU ocioso, boot 2,5 ms |
| **2 — micro-VM** | kernel, memória, dispositivos | um guest por usuário | ~5 MiB VMM + guest (kernel ~4 MiB, rootfs ~5 MiB) |
| **3 — navegador + cofre** | sessão de navegador, segredos | perfil de navegador + chaves por usuário | não medido |

### Degrau 1 — o processo é o inquilino  · **entregue**

O agente roda como um processo do usuário. O isolamento é o do sistema
operacional: mesmo UID, mesmo kernel, mesmos dispositivos.

**O que está de pé, medido hoje neste ambiente:**

```
VmRSS         4.340 kB   (3 threads, ocioso, servidor de gatilho no ar)
VmSize       30.704 kB
CPU ocioso    0 ticks em 6 s
boot          2,5 ms     (mediana de 5 execuções)
estado        ~58 KB em disco (config + sqlite + .lock)
deps          5 (libc, libm, libsqlite3, vdso, ld)
```

O que já dá isolamento real *dentro* do degrau 1:

- `AGNT_HOME` — um diretório por agente; nenhuma escrita fora dele
- `flock(LOCK_EX|LOCK_NB)` sobre `$AGNT_HOME/.lock` — duas instâncias no mesmo
  estado não sobem (RFC-002)
- `run_shell_command` sob `bwrap` — **falha fechada** sem `bwrap` e sem
  `AGNT_SHELL_SANDBOX=off` (`src/adapters/tools/execution.odin`)
- prazo de turno e SIGTERM com checkpoint (RFC-002)
- segredos só em memória: `curl` saiu do caminho das credenciais

O que o degrau 1 **não** isola, e é honesto dizer: um comando de shell com
`AGNT_SHELL_SANDBOX=off` roda com o UID do agente — lê `~/.ssh`, mata vizinhos,
consome CPU sem limite. `bwrap` fecha isso pela metade: mesmo UID, namespace
próprio, mas sem liminar de memória nem de CPU.

### Degrau 2 — micro-VM  · **não implementado, não medível aqui**

A ideia: cada usuário ganha um guest próprio. Kernel separado, memória
separada, dispositivos mínimos. O agente de dentro do guest não tem como tocar
o host, mesmo com um buraco de RCE no shell.

**O que medi neste ambiente, e o resultado:**

| verificação | resultado |
|---|---|
| `/dev/kvm` | **não existe** |
| `firecracker`, `qemu-system-x86_64`, `nsjail` | **não instalados** |
| `apt` / download de binário | **bloqueado** (só 6 hosts liberados) |
| `unshare --user --pid --mount` | **funciona**, mediana **3,34 ms** |
| cgroup v2 (`cpuset cpu io memory pids`) | **presente** e legível |
| memória bloqueada (`ulimit -l`) | **8 MB** — insuficiente para guest RAM fixada |

Sem `/dev/kvm` não há virtualização assistida por hardware; emulação pura
(`qemu` TCG) existe, mas não está instalada e o custo não se parece com nada que
eu pudesse chamar de produção.

**Conclusão declarada: o degrau 2 não pode ser provado neste ambiente.** Não vou
entregar desenho com números inventados. O que segue é a decisão de projeto, sem
prova de execução — e está marcado como tal.

**Decisão de projeto (sem prova):** o caminho barato para o degrau 2 neste
código não é Firecracker. É o que já existe e já mediu: `unshare` (3,34 ms) +
cgroup v2 para teto de memória/CPU. Isso é **degrau 1,5** — isolamento de
namespace com limites de recurso, sem kernel separado. O `bwrap` que já usamos
faz exatamente essa chamada por baixo, então o custo de adotar limites de cgroup
é adicionar escrita em `/sys/fs/cgroup`, não um novo runtime.

Entrega com prova possível hoje: **teto de memória e CPU por sessão de shell via
cgroup v2**, medindo o consumo antes e depois. Isso fecha "um agente não derruba
o vizinho", que é a metade útil do degrau 2. O kernel separado continua exigindo
máquina com virtualização.

### Degrau 3 — navegador headless e cofre  · **não implementado**

Duas peças, propósitos diferentes:

1. **Navegador headless** — o agente navega. Sem `/dev/kvm` e sem `chromium`
   neste ambiente (confirmado nas rodadas anteriores), não é medível aqui.
2. **Cofre de credenciais** — os tokens do MCP/OAuth hoje vivem em memória e em
   `0600` em disco. Um cofre (chave derivada de senha, ou `secret-service`) é
   trabalho de criptografia, não de infraestrutura — **é medível neste
   ambiente**, e é a parte do degrau 3 que não depende de hardware.

## 3. Por que a ordem é esta

Não é ordem de ambição, é ordem de **o que a medição sustenta**:

| degrau | medível aqui | custo de errar | ordem |
|---|---|---|---|
| 1 | sim, com números | baixo | feito |
| 1,5 (cgroup) | **sim** | baixo | próxima |
| 2 (micro-VM) | **não** — falta `/dev/kvm` | alto (desenho sem prova) | depois de máquina com KVM |
| 3 (cofre) | **sim** | médio (cripto errada é silenciosa) | independente |

O degrau 1 já entrega o produto: o agente sobrevive ao restart e acorda sozinho.
Os degraus 2 e 3 vendem **multi-tenant**, que só importa quando há mais de um
usuário no mesmo host — e nesse dia o primeiro requisito não é isolamento, é
saber quanto cada um consome. Que é exatamente o que o cgroup do degrau 1,5
resolve.

## 4. Alternativa rejeitada: container Docker por usuário

Rejeitada por três motivos medidos:

1. **Docker não está instalado** e não há como instalar neste ambiente.
2. **Peso**: um daemon por host, imagens de centenas de MB, contra um binário de
   1,26 MB com 5 dependências.
3. **Isolamento menor que o que já temos de graça**: container compartilha
   kernel; `unshare` + cgroup dá o mesmo isolamento sem daemon. Se o objetivo é
   kernel separado, container não serve; se o objetivo é namespace com limite,
   `unshare` já resolve e já está no caminho do `bwrap`.

## 5. O que fica sem prova

- **Degrau 2 inteiro**: sem `/dev/kvm`, sem `firecracker`/`qemu`, sem `apt`. Os
  números de "~5 MiB VMM + guest" são **referência pública**, não medição minha.
- **Boot de guest**: não medido (não há como subir um).
- **`ulimit -l` = 8 MB**: suficiente para o que o agente faz hoje, insuficiente
  para guest RAM fixada. Se o degrau 2 for adiante aqui, esse limite é o
  primeiro obstáculo — e não é do agente, é do host.
- **Navegador headless**: sem `chromium`.
- **Cofre de credenciais**: não desenhado; a parte medível (cripto) não foi
  atacada ainda.

## 6. Degrau 1,5 — entregue, e com o desenho corrigido pela medição

O plano era cgroup v2. **A medição derrubou o plano:**

| tentativa | resultado |
|---|---|
| `mkdir /sys/fs/cgroup/agnt` | `Permission denied` |
| `unshare --cgroup --mount` | `Operation not permitted` |
| `systemd-run --user --scope` | `Failed to connect to bus: No medium found` |
| `cgroup.subtree_control` gravável | nenhum |
| `sudo mkdir` + `memory.max=20M` | **funciona** — OOM, `memory.peak` 19.996.672 |

Ou seja: cgroup funciona aqui **só como root**. Um agente que precisa de root
para se limitar é um agente que já perdeu — e o produto roda como usuário.

**Entregue em vez disso:** `prlimit` por comando, sem privilégio nenhum.

```
prlimit --as=<bytes> --data=<bytes> --cpu=<secs> -- <sandbox>
```

Medido, sem root:

| limite | efeito |
|---|---|
| `--as=20000000` (20 MB), alocar 100 MB | `MemoryError` limpo, exit 1 |
| `--cpu=1`, laço infinito | morre em **1,00 s** |

O que isso não pega: um `fork` que gera filhos (RLIMIT é por processo). Para
multi-tenant de verdade, cgroup — e root — continuam sendo o caminho.

### O bug que a prova com o binário encontrou

`--as=64M` **não é 64 megabytes**: o `prlimit` do util-linux 2.38 lê o sufixo
como bytes e o processo morre com SIGSEGV no carregamento do interpretador.
Um limite de 64 bytes mata até o `/bin/true`.

O sintoma é cruel: parece falta de memória da máquina, não unidade errada. O
argv estava "bem formado" e o teste do argv passava. Só executar pegou. Por
isso a unidade agora é bytes explícitos (`--as=67108864`), com o motivo no
código.

## 7. O que continua esperando máquina com `/dev/kvm`

Kernel separado. Tudo o mais do caminho para multi-tenant que este ambiente
consegue provar está provado.