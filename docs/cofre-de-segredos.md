# Cofre de segredos — o que foi cifrado, com prova

**Status:** entregue · **Data:** 2026-11-28
**Escopo:** `oauth.json` (tokens MCP/OAuth) e `.env` (chaves de API)
**Cripto:** XChaCha20-Poly1305 + HKDF-SHA256, ambos do `core:crypto` do Odin

---

## 1. O que estava em claro

Antes desta rodada, dois arquivos guardavam credencial em texto puro, protegidos
só por permissão de arquivo:

| arquivo | conteúdo | proteção anterior |
|---|---|---|
| `config/oauth.json` | `access_token`, `refresh_token`, `client_secret` | `chmod 0600` |
| `config/.env` | `*_API_KEY`, `TELEGRAM_TOKEN` | `chmod 0600` |

`0600` protege contra outro usuário da máquina. Não protege contra backup
vazado, sync de pasta, commit acidental, cópia do diretório para outra máquina
ou disco descartado sem wipe — que é justamente o que acontece com diretório de
configuração.

## 2. Modelo de ameaça — o que isto protege

Medido neste ambiente antes de decidir:

| verificação | resultado |
|---|---|
| `core:crypto` disponível | `argon2id`, `chacha20poly1305`, `hkdf`, `sha2` |
| keyring de SO (`secret-tool`, `gnome-keyring`) | **ausente** |
| D-Bus | **ausente** (`/run/dbus` não existe) |
| TPM | **ausente** (`/dev/tpm*`) |
| `/dev/urandom` | presente |

**Protege:**

- backup/sync vazado (Dropbox, Time Machine, `rsync` para outro host)
- commit acidental do diretório de configuração
- cópia do diretório de estado para outra máquina
- outro usuário do host lendo por engano
- disco/volume descartado sem wipe

**NÃO protege:**

- quem lê o diretório de estado **na mesma máquina**, como o próprio usuário do
  agente. A chave (`vault.key`) mora ao lado dos arquivos, `0600`.

Isso não é falha de implementação, é o limite do modelo escolhido. Contra esse
adversário só há duas saídas: senha (Argon2id) ou keyring de SO. Nenhum dos dois
existe aqui — keyring/D-Bus/TPM estão ausentes, e senha quebra o boot:

`load_tokens` roda na inicialização do serviço (`http.odin:354`), quando não há
ninguém para digitar. Um cofre que pede senha às 3h da manhã numa tarefa
agendada é um cofre que quebra o produto.

## 3. O formato

```
agnt-vault-1
<base64: nonce(24) || tag(16) || ciphertext(n)>
```

Uma linha em claro, e ela é o cabeçalho. Isso permite:

- **versão explícita**: um arquivo de versão futura falha com mensagem clara, em
  vez de erro de autenticação indecifrável
- **`cat` seguro**: ler o arquivo não sugere que ele está corrompido
- **AAD amarrado à versão**: o blob de uma versão não autentica na outra

A chave é derivada com HKDF-SHA256 de 32 bytes de `/dev/urandom`, gravados em
`vault.key` (0600):

```
prlimit... --chave---  vault.key (32 B, /dev/urandom)
                          │
                    HKDF-SHA256(info="agnt vault key v1")
                          │
                    chave de uso (32 B)
```

Derivar em vez de usar os 32 bytes direto deixa espaço para uma subchave por
arquivo amanhã sem trocar o arquivo de chave.

## 4. O que mudou em cada arquivo

### `oauth.json` — cifrado inteiro

`load_tokens` lê via `vault_read_file`, que decifra **ou**, se o arquivo ainda
estiver em claro, devolve o JSON e cifra na primeira leitura (migração
preguiçosa). `save_tokens` grava com `vault_write_file` — temporário + `rename`,
para uma queda no meio não deixar cofre pela metade (que, sendo autenticado,
seria ilegível para sempre).

### `.env` — dividido em dois arquivos

Aqui a primeira tentativa foi cifrar tudo e remover o `.env`. **Estava errado, e
a execução provou.**

`OPENAI_COMPATIBLE_API_BASE`, `DEFAULT_MODEL` e `AGNT_HOOK_PORT` não são
segredo. Cifrá-los junto fez o agente subir sem provedor configurado:

```
[Config] Carregando config global: /tmp/hcofre/config/.env
[Cofre] /tmp/hcofre/config/.env cifrado (segredos fora do disco em claro).
[Init] Usando Telegram Channel.                        ← pegou TELEGRAM_TOKEN
[Erro] Nenhum provedor configurado. Rode ./agnt --setup ← base e modelo sumiram
```

O `.env.enc` tinha 89 bytes: só as linhas de segredo. A configuração pública
tinha ido embora com a remoção.

Formato final:

| arquivo | conteúdo | em claro? |
|---|---|---|
| `.env` | base do provedor, modelo, porta, comentários | sim (não é segredo) |
| `.env.enc` | `*_API_KEY`, `*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*_KEY` | não |

A migração reescreve o `.env` só com as linhas públicas e grava os segredos em
`.env.enc` **antes** de tocar no `.env` — se a escrita falhar, o original
continua completo. Nunca remove.

O reconhecimento é por nome da chave, não por posição:

```odin
is_secret_key :: proc(key: string) -> bool {
    API_KEY | TOKEN | SECRET | PASSWORD | sufixo _KEY | sufixo APIKEY
}
```

## 5. Provas

**Suíte: 205 testes** (+12), 7,7 s, verdes. `odin check` e `odin build src -vet`
limpos.

### Testes do cofre (9)

| teste | o que prova |
|---|---|
| fecha e abre | o formato fecha e abre; o texto cifrado **não contém** o segredo |
| chave errada falha | AEAD recusa; sem isso, chave errada devolveria lixo e o erro apareceria longe da causa |
| arquivo alterado falha | 1 byte trocado no base64 → não decifra |
| reconhece arquivo em claro | JSON puro não é erro, é "outro formato" — é o que permite migrar |
| chave não é recriada | se fosse, todo segredo já cifrado viraria lixo silencioso |
| chave truncada é recusada | 5 bytes não viram chave de 32 |
| migra na leitura | 1ª leitura cifra o arquivo; 2ª devolve o mesmo conteúdo |
| grava atômico | o `.tmp` não sobra depois do `rename` |
| permissões | `vault.key` é `0600` (grupo e outros não leem) |

### Testes de `.env` (3)

Separação público/segredo, ausência de `.env.enc` quando não há segredo, e os
padrões de nome (`MY_KEY` é segredo, `AGNT_HOOK_PORT` não).

### Com o binário real

**1. Migração do `.env`:**

```
antes:  .env com OPENAI_COMPATIBLE_API_KEY=sk-segredo-super-secreto-123
boot 1: [Cofre] chave criada em vault.key (0600)
        [Cofre] segredos cifrados em .env.enc; o .env ficou só com o público
depois: grep -rl "sk-segredo" /tmp/hc2  →  nenhum arquivo
        .env = base + DEFAULT_MODEL   |   .env.enc = agnt-vault-1 (0600)
```

**2. Boot seguinte, lendo do cofre:**

```
[Init] Usando Provedor em http://127.0.0.1:34590/v1/chat/completions (Modelo: m)
```

O agente decifrou a chave de API e completou uma requisição. É a prova de que o
ciclo fecha: cifrou no boot anterior, decifrou neste.

**3. `oauth.json` do fluxo OAuth completo** (`test_oauth_fluxo_completo_e_refresh`,
com diretório preservado para inspeção):

```
-rw------- 510 B  oauth.json      →  primeira linha: agnt-vault-1
grep -c access_token → 0          (o token não está em claro)
```

## 6. Custo

| | antes | depois |
|---|---|---|
| binário | 1.265.136 B | 1.309.512 B (**+44.376**, cripto do core) |
| boot | 1,69 ms | 1,78 ms (mediana de 5; +0,09 ms para decifrar o `.env`) |
| dependências | 5 | 5 |

## 7. O que fica sem prova

- **Resistência a quem lê o diretório de estado na mesma máquina.** Não resiste,
  por desenho. Ver §2.
- **Keyring de SO.** Ausente no ambiente; o caminho existe e não foi exercitado.
- **TPM/selo de hardware.** Ausente.
- **Rotação de chave.** Não implementada: trocar `vault.key` torna os segredos
  ilegíveis (a mensagem de erro diz isso, mas não há comando de re-cifragem).
- **Wipe de memória.** O texto em claro vive em `[]byte` do alocador do Odin; não
  há `explicit_bzero` depois do uso. Um core dump pode conter o token.

## 8. Alternativas rejeitadas

**Senha com Argon2id.** Rejeitada porque `load_tokens` roda no boot do serviço.
Quebra tarefa agendada e reinício sem terminal. O formato já aceita um segundo
"key slot" no futuro sem migração.

**Cifrar o `.env` inteiro e remover o original.** Tentada e medida — quebra a
configuração pública (§4). Rejeitada em favor de `.env` + `.env.enc`.

**`systemd-creds` / `secret-service`.** Nenhum dos dois existe no ambiente
(sem D-Bus, sem keyring), e ambos amarram o agente a um init/desktop específico.
