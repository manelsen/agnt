# Custo do cliente HTTP no binário — medido em Odin

Pergunta: **quanto o HTTP próprio engorda o `agnt` compilado?**

Resposta: **244 KB (16,6%) com `-o:speed`, sendo só 6 KB do cliente HTTP** — o
resto é código que só existe porque algo no `agnt` faz requisições (OAuth, MCP,
providers). O cliente em si é 4 KB de código executável.

Medido com o compilador funcionando (ver `docs/toolchain-odin.md`), não por
estimativa. Data: 2026-11-28.

## Método

Três árvores com o **resto do código idêntico**, diferindo só no cliente HTTP:

| build | o que tem | como foi feito |
|---|---|---|
| **A** completo | `http_client.odin` + `http_url.odin` + `tls.odin` | `odin build src -o:speed` |
| **E** sem TLS | HTTP real, `tls_available` devolve `false` | `tls.odin` removido, stub de 5 linhas; bloco TLS de `conn_open`/`conn_write`/`conn_read` substituído por `return .Tls_Unavailable` |
| **B** sem HTTP | nada | os três arquivos removidos e substituídos por `http_stub.odin` com a **mesma superfície** (`http_do`, `http_do_stream`, `Http_Response`, `Http_Error`…) devolvendo erro |

A > E > B é garantido pela construção. A diferença A−B é exatamente o custo do
cliente HTTP; E−B isola a parte TLS.

## Resultado

`-o:speed` (o modo do `DEPLOY.md`):

| | arquivo | `.text` (código) |
|---|---|---|
| **A** completo | 1.467.448 | 923.915 |
| **E** sem TLS | 1.461.216 | 919.755 |
| **B** sem HTTP nem TLS | 1.223.248 | 763.931 |
| **A − B** | **244.200 B (16,6%)** | **159.984 B** |
| ↳ HTTP puro (A − E) | 6.232 | 4.160 |
| ↳ TLS (E − B) | 237.968 | 155.824 |

`-o:size`:

| | arquivo |
|---|---|
| **A** completo | 1.049.320 |
| **B** sem HTTP | 858.304 |
| **A − B** | **191.016 B** |
| ↳ HTTP puro | 5.376 |
| ↳ TLS | 185.640 |

O padrão se mantém: **o TLS domina; o cliente HTTP é 3% do custo que ele
desbloqueia.**

## Onde vão os 244 KB

Por seção do ELF (A − B):

| seção | bytes | o que é |
|---|---|---|
| `.text` | 159.984 | código |
| `.rela.dyn` | 26.736 | tabela de relocação do loader |
| `.data.rel.ro` | 21.376 | vtables/type info (read-only após relocação) |
| `.rodata` | 19.472 | strings, nomes de tipo |
| `.eh_frame` + `.eh_frame_hdr` | 5.776 | unwind |
| `.odinti` | 4.832 | tabela de type info do Odin |
| `.bss` | 352 | — |

## Quem puxa o quê

As 77 funções que só existem no build com HTTP somam 143.829 B de `.text`:

| categoria | bytes | funções |
|---|---|---|
| código do `agnt` que usa HTTP (OAuth, MCP, providers) | 56.875 | 21 |
| **nosso cliente HTTP** | **24.852** | 9 |
| resolvedor DNS do `core:net` | 24.348 | 12 |
| hash/base64 (MD5/SHA do OAuth) | 20.179 | 4 |
| suporte de runtime/core | 6.804 | 10 |
| outros | 10.771 | 21 |

As maiores: `mcp::oauth_authorize` 24,6 KB, `agnt_util::http_do_stream` 20,7 KB,
`crypto_hash::hash_bytes` 16,8 KB, `providers::stream_chunk_cb` 9 KB,
`net::get_dns_records_from_os` 7,6 KB.

**Leitura:** o cliente HTTP não é um bloco isolado de 244 KB. Ele **reativa**
código que o linker descartaria — `oauth_authorize` sozinho é maior que o
cliente inteiro. Com `curl` como subprocesso, esse código sumiria do binário:
a lógica de OAuth viraria parsing de saída de processo.

## Contexto: quanto é "grande"

- binário Odin vazio: **21.952 B** (16,7 KB de `.text`)
- runtime do Odin presente em qualquer programa: ~764 KB de `.text` (o build B)
- `agnt` completo: **1.467.448 B**

O cliente HTTP é **16,6%** do binário. O `-o:size` reduz o arquivo em 28%
(1.049.320) — e nesse modo o HTTP custa 191 KB em vez de 244 KB.

## O que isto muda na decisão

O argumento de tamanho **não** favorece o cliente próprio: 244 KB contra os
~0 B de código que o `libcurl` dinâmico adicionaria ao binário. O `libcurl`
custa 15,9 MB em bibliotecas no disco e 30 dependências; o cliente próprio
custa 244 KB no binário. Um é espaço em disco do sistema, o outro é espaço em
disco do programa.

O motivo real de escrever o cliente continua sendo o que era: a credencial
nunca passa por `argv` nem por arquivo temporário. Se o critério fosse o
binário, o `curl` ganharia — e é bom que isso esteja medido em vez de
suposto.

## Reproduzir

```sh
odin build src -o:speed -out:A            # completo
# E: remover tls.odin, stubar tls_*, cortar o bloco https de conn_open
# B: remover http_client/http_url/tls, http_stub.odin com a API
objdump -h A B | grep -E "\.text|\.rodata|\.rela.dyn"
nm --defined-only -S E | awk '$3=="t"' > e.syms   # e comparar com B
```

As árvores de medição são descartáveis (`/tmp/custo`), não versionadas.
