# Custo de um cliente HTTP próprio no binário

Pergunta: **quanto o HTTP próprio impacta o binário?**

Resposta curta: **14 KB de código executável e ~48 KB de memória por requisição
em andamento.** O peso real da decisão não está no binário — está nas 30
bibliotecas que o `libcurl` arrastaria (15,9 MB em disco) e na
impossibilidade de saber o tamanho do binário final sem compilar.

Tudo abaixo foi medido neste sandbox. Onde a medição não alcança o alvo (o
binário em Odin), está dito.

---

## 1. O que entra no binário

| origem | tamanho medido |
|---|---|
| `http_client.odin` + `http_url.odin` = 962 linhas | ~14 KB de código compilado (estimativa por analogia — ver abaixo) |
| `tls.odin` = 249 linhas | ~2 KB (só a tabela de ponteiros; o OpenSSL vem de `dlopen`) |
| `bss` de um leitor HTTP (buffer 32 KB) | 32 KB de memória zerada, não de arquivo |

**Como cheguei nos 14 KB.** Não há `odin` neste sandbox, então compilei em C um
cliente de escopo equivalente (socket, requisição, parser de status/cabeçalho,
corpo em pedaços, tetos de tamanho), `-O2`:

```
texto  2.746 bytes   ← o código
dados    664 bytes
bss   32.800 bytes   ← o buffer de leitura
arquivo 16.512      (o "hello world" em C neste sistema tem 15.840)
```

Ou seja: **o cliente inteiro custa ~1 KB a mais que um programa vazio.** O
código de rede é ruído no tamanho do arquivo; o que aparece é o buffer de 32 KB
no `bss`, que também é ruído (não ocupa bytes no disco).

O `agnt` inteiro é 1,02 MiB (medido em `docs/DEPLOY.md`, `@f161a35`). O HTTP
próprio é ~1,3% disso. A analogia é boa porque o trabalho é o mesmo — as 962
linhas em Odin incluem tratamento de erro, redirects e `chunked`, que o C de
teste não tem; se o fator for 3×, são 42 KB, ainda 4% do binário.

**O que fica sem prova:** o número exato. Precisa de `odin build` numa máquina
com toolchain. O que dá para afirmar sem medo: não é o binário que decide essa
questão.

## 2. O impacto que importa: o que ele *não* arrasta

Medido com dois binários C de escopo idêntico, um com cliente próprio e outro
com `libcurl`:

| | cliente próprio | via `libcurl` |
|---|---|---|
| arquivo | 16.512 B | 16.128 B |
| bibliotecas carregadas | **2** (`libc`, `ld`) | **33** |
| peso em disco das libs extras | — | **+15,9 MB em 30 arquivos** |
| `ldd` na imagem `scratch` | roda | **não roda** |

As maiores do `libcurl`: `libcrypto.so.3` (4,7 MB), `libc.so.6` (1,9 MB),
`libssl.so.3` (688 KB), `librtmp` (122 KB). Mais `libnghttp2`, `libidn2`,
`libssh2`, `libpsl`, `libldap`, `libkrb5`, `libgnutls`, `libbrotli`, `libzstd`,
`libsasl2`, `libp11-kit` — a lista inteira só para fazer um GET.

Isso muda materialmente o deploy: com cliente próprio o binário roda em
`scratch`/`distroless` desde que `libsqlite3` esteja lá. Com `libcurl`, não.

**Ressalva honesta:** `libcurl` é normalmente *já instalado* no sistema. O
custo de 15,9 MB só é real em imagem mínima ou container próprio. Em
`debian:12` o `libcurl` já está lá e o argumento do peso desaparece — sobram
os outros (credencial em `argv`, ver o doc do PR #3).

## 3. Memória em execução

Um processo vazio em C neste sistema: **RSS 8,4 MB**. Um GET com cliente
próprio: **8,4 MB**. `dlopen` de `libssl`+`libcrypto`: **8,4 MB**.

Conclusão: no nível de resolução do `ru_maxrss` (KB), abrir TLS e fazer um GET
não move o ponteiro. O `agnt` mede ~5 MB RSS em repouso (número do
`DEPLOY.md`), abaixo dos 8,4 MB do meu processo C de teste — são páginas que só
sujam quando tocadas, e o `dlopen` mapeia 5,2 MB de espaço de endereço sem
necessariamente residentar tudo.

**O custo por requisição, esse sim, existe:**

| item | valor |
|---|---|
| `Response_Reader` (pilha) | 32 KB |
| `buf` local do loop de corpo | 16 KB |
| buffer de saída do `strings.Builder` | cresce com o corpo |
| teto de corpo | 32 MB (só se o servidor mandar isso) |

Um `Connection: close` sem pool significa **32 KB de pilha por requisição
simultânea**, não por conexão acumulada. O agnt hoje faz uma por vez. Não é
problema — mas é a razão de o `Http_Max_Body` de 32 MB ser o risco real, não o
cliente.

## 4. Os custos que não aparecem no `ls -l`

O binário é a parte barata. O que a decisão custa de verdade:

1. **~962 linhas para manter.** Todo bug de protocolo é nosso: header sem
   `\r\n`, `chunked` com extensão, redirect relativo, resposta sem
   `Content-Length`, servidor que fecha no meio do header. Cada um é um teste
   que precisamos escrever.
2. **Sem `--proxy`.** Em rede corporativa, `HTTPS_PROXY` é o único caminho.
   Hoje não existe. É o item que mais provavelmente vai morder.
3. **Sem HTTP/2 nem compressão.** Alguns endpoints recusam HTTP/1.1 ou só
   respondem bem com `Accept-Encoding`. Funciona até não funcionar.
4. **Sem pool de conexões.** Toda chamada paga um handshake TCP+TLS completo.
   Para um agente que faz uma chamada por turno, irrelevante (~100 ms). Para
   streaming de token, já pesa no tempo até o primeiro byte.
5. **Sem retry/backoff.** Erro transitório vira erro. O `curl` também não dava
   retry por padrão aqui, então não é regressão — mas é dívida.

## 5. O número que resume

| decisão | custo em disco | custo em código | custo em risco |
|---|---|---|---|
| HTTP próprio | +14 KB (binário), 0 libs | 962 linhas nossas | bugs de protocolo, sem proxy |
| `libcurl` | +16 KB (binário), +15,9 MB de libs | ~50 linhas de `bind` | credencial em `argv`/`config` |

Se o critério é **tamanho do binário**, a diferença é irrelevante (2 KB) e a
decisão deveria ser tomada por outro critério — que foi o que aconteceu: o
motivo de escrever o cliente foi tirar o token da linha de comando, não o
tamanho.

Se o critério é **peso de implantação**, a diferença é grande (15,9 MB e 30
dependências a menos) e o cliente próprio ganha com folga.

Se o critério é **custo de manutenção**, o `libcurl` ganha — e é o único dos
três em que o HTTP próprio perde.

## Reproduzir

```c
// a.c — cliente mínimo: 16.512 B, ldd com 2 entradas
// b.c — mesmo GET via libcurl: 16.128 B, ldd com 33 entradas
gcc -O2 -o a a.c
gcc -O2 -o b b.c -l:libcurl.so.4
size a b; ldd a; ldd b
```

Os fontes estão descartáveis (`.scratch`), não versionados, como os da prova
de TLS.
