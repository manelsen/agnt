# As três decisões do bubblewrap, medidas

Estavam abertas desde a rodada 13. Este documento responde com experimento, não
com opinião. Data: 2026-11-28.

## O ponto de partida: hoje não há isolamento nenhum

`run_shell_command` executa `bash -c "<comando>"` com `os.Process_Desc` vazio —
sem `cwd`, sem `env`, sem timeout, com o mesmo UID do agente. Medido:

```
$ id
uid=1001(user) gid=1001(user) groups=1001(user),27(sudo),100(users)
$ ls /home/user/agnt/.git/config
/home/user/agnt/.git/config          ← vê o config do git (que tem credencial)
$ cat /etc/shadow
(sem permissão — o UID salva aqui, não o sandbox)
```

`bwrap` **não está instalado** neste ambiente e não há como instalar (`apt`
bloqueado). Mas o mecanismo por baixo dele — user namespaces + bind mounts —
existe e foi testado. É o que decide as três perguntas.

## Decisão 1 — `--share-net`?

**Recomendação: sem rede por padrão (`--unshare-net`), com `network: true`
por servidor MCP quando necessário.**

Medido:

| cenário | resultado |
|---|---|
| rede do host (padrão do bwrap) | `https://api.github.com` → **200** |
| `--unshare-net` | **`Temporary failure in name resolution`** |
| loopback dentro do namespace | sobe com `ip link set lo up` (UP, LOWER_UP) |

Consequências da escolha:

- **A favor de cortar**: o agente já faz rede pelo cliente HTTP em processo,
  não pelo shell. Uma tool que precisa de `curl` é exceção, não regra. Cortar a
  rede transforma "exfiltração por comando" em erro de DNS.
- **Contra**: MCP por stdio que sobe um servidor local precisa de loopback —
  por isso o `lo` subir dentro do namespace. MCP por HTTP precisa de rede, e aí
  a chave é a terceira decisão.
- **O que NÃO resolve**: cortar rede não impede leitura de arquivo. São eixos
  diferentes e precisam dos dois.

## Decisão 2 — montar `~/.agnt` dentro do sandbox?

**Recomendação: montar `~/.agnt/workspace` em `/workspace` (rw) e `~/.agnt` em
`/agnt` somente-leitura — nada além disso.**

Medido, no namespace com `/home/user` substituído por um diretório vazio:

```
$ ls ~/.ssh                     → vazio (não vê)
$ ls /home/user/agnt/.git       → vazio (não vê)
$ touch /workspace/escrito      → funciona (o workspace é rw)
```

Por que só-leitura em `~/.agnt`: `config/.env` (a API key) e `oauth.json`
(0600) moram lá. Montar `/agnt` rw daria à tool de shell o poder de reescrever
a própria configuração de permissões — o sandbox passaria a depender de um
arquivo que o sandbox pode editar.

O caso real de uso que exige `/agnt` é o MCP: `mcp.example.json` e os tokens
OAuth. Ler é suficiente para o processo; escrever (refresh de token) acontece
no agente, não na tool.

## Decisão 3 — falhar fechado ou aberto sem `bwrap`?

**Recomendação: fechado por padrão, aberto por configuração explícita.**

O argumento é o mesmo da verificação TLS: degradar em segurança é pior que
falhar visivelmente. Mas aqui há um custo que o TLS não tinha — o agente
**para de funcionar** em máquinas sem bwrap (macOS, Alpine sem `bubblewrap`,
container sem user namespaces).

Medido nesta máquina (o cenário "sem bwrap" é o de hoje):

| requisito | estado |
|---|---|
| `bwrap` instalado | **não** |
| `unshare` (util-linux) | sim, 2.38.1 |
| user namespaces | habilitados (`max_user_namespaces` = 15734) |
| bind mount dentro do namespace | funciona |
| sudo sem senha | sim (não é o caso de um usuário comum) |

A via de escape honesta: `sandbox: "off"` na config, com aviso na inicialização
(`[AVISO] run_shell_command sem isolamento: bwrap não encontrado`). Fechar sem
saída empurra o usuário para `sudo agnt`, que é pior que o problema.

## O que eu faria, em ordem

1. **Detectar e avisar** (barato, sem dependência): se `bwrap` existe, usar;
   se não, avisar uma vez. Isso já muda o comportamento de "silenciosamente
   sem sandbox" para "explicitamente sem sandbox".
2. **`--die-with-parent`, `--unshare-pid`, `--unshare-net` e `--ro-bind /usr`
   + `--bind $workspace /workspace`** como perfil padrão. Corta rede e
   processo, sem tirar o que a tool precisa.
3. **`--ro-bind ~/.agnt /agnt`** para leitura de config e tokens.
4. **Timeout e `cwd`** em `run_shell_command` — independente do bwrap, e hoje
   não existem. Um `bash -c "sleep 1d"` trava o agente para sempre.

O item 4 é o único que não depende de decisão nenhuma: é bug.

## O que fica sem prova

Não pude executar `bwrap` — ele não existe aqui e `apt` está bloqueado. O que
foi medido é o **mecanismo** (namespaces, bind mounts, rede cortada), que é o
que decide as três perguntas. A camada de argumentos do bwrap é fina e
documentada; a diferença entre ela e o que testei é a sintaxe, não a
semântica.

O item 1 (detectar e avisar) é implementável sem bwrap e sem privilégio.
