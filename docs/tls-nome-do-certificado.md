# Verificação do nome no certificado TLS

> **Nota (2026-12):** a implementação migrou do OpenSSL `dlopen` para mbedTLS
> 3.x linkado estaticamente. A checagem equivalente é
> `mbedtls_ssl_set_hostname`, que faz SNI e valida SAN/CN. O experimento abaixo
> registra a medição original com OpenSSL e continua sendo a referência do
> comportamento esperado.

Documento de medição. Tudo aqui foi **executado** — e a partir desta rodada,
**em Odin**, com o código real de `src/agnt_util/http_client.odin`. Data: 2026-11-28.

## O problema

`SSL_VERIFY_PEER` sozinho responde "este certificado foi assinado por uma CA em
que eu confio?". Ele **não** responde "este certificado é para o servidor com
quem eu estou falando?". Um certificado válido emitido para `outro.dominio`
passa nessa checagem quando o atacante controla o DNS/roteamento: a cadeia
está correta, o nome não.

A peça que falta é `X509_VERIFY_PARAM_set1_host(param, host, 0)`, chamada sobre
o param do `SSL` antes do handshake.

## Como foi medido

Toolchain montada do zero (ver `docs/toolchain-odin.md`). Um programa Odin
importa `agnt_util` — **o pacote do projeto, sem cópia** — e chama
`http_do` contra quatro servidores TLS locais reais, com certificados
assinados por uma CA de teste instalada no bundle do sistema:

- `api.exemplo.com` → 127.0.0.1:4444
- `outro.dominio` → 4445
- `*.a.exemplo.com` → 4446
- `*.exemplo.com` → 4447
- `/etc/hosts` aponta os cinco nomes para 127.0.0.1.

O "antes" foi medido com a mesma árvore, trocando uma única condição
(`set1_host` desligado) e recompilando; a árvore foi restaurada em seguida
(`git diff` vazio).

> **A armadilha que custou uma rodada:** `api.exemplo.com` **resolve de
> verdade** na internet (104.247.81.99). Sem `/etc/hosts`, o teste falava com
> um servidor remoto e reportava "Tls_Handshake" para todos os casos, o que
> parecia falha fechada e era DNS.

## Resultado

```
$ odin build . -out:prova && ./prova
TLS disponível: true
verificação de nome carregada: true

cert api.exemplo.com <- pedindo api.exemplo.com  -> ACEITO   (err=None) OK
cert outro.dominio   <- pedindo api.exemplo.com  -> RECUSADO (err=Tls_Handshake) OK
cert *.exemplo.com   <- pedindo api.exemplo.com  -> ACEITO   (err=None) OK
cert *.exemplo.com   <- pedindo a.b.exemplo.com  -> RECUSADO (err=Tls_Handshake) OK
cert *.exemplo.com   <- pedindo exemplo.com      -> RECUSADO (err=Tls_Handshake) OK
cert *.a.exemplo.com <- pedindo b.a.exemplo.com  -> ACEITO   (err=None) OK

6/6
```

O "antes", com `set1_host` desligado:

```
cert outro.dominio   <- pedindo api.exemplo.com  -> ACEITO   <<< ERRADO
cert *.exemplo.com   <- pedindo a.b.exemplo.com  -> ACEITO   <<< ERRADO
cert *.exemplo.com   <- pedindo exemplo.com      -> ACEITO   <<< ERRADO
3/6
```

| certificado apresentado | nome pedido | sem `set1_host` | com `set1_host` |
|---|---|---|---|
| `api.exemplo.com` | `api.exemplo.com` | aceito | **aceito** ✅ |
| `outro.dominio` | `api.exemplo.com` | **aceito** ❌ | **recusado** ✅ |
| `*.exemplo.com` | `api.exemplo.com` | aceito | **aceito** ✅ |
| `*.exemplo.com` | `a.b.exemplo.com` | aceito | **recusado** ✅ |
| `*.exemplo.com` | `exemplo.com` | aceito | **recusado** ✅ |
| `*.a.exemplo.com` | `b.a.exemplo.com` | aceito | aceito (correto) ✅ |

## O defeito que a execução revelou (na própria correção)

A primeira versão da correção adicionava, além do `set1_host`, a flag
`X509_V_FLAG_NO_PARTIAL_WILDCARDS`, na suposição de que "mais restritivo =
mais seguro". Medido:

```
cert *.exemplo.com  <-  api.exemplo.com     COM a flag: RECUSADO
```

Ou seja: o formato de certificado que **todo CDN usa** (`*.dominio.com`)
passaria a ser rejeitado. A "melhoria de segurança" derrubaria praticamente
todo `https` atrás de CDN. A flag foi removida.

Duas lições registradas:

1. **Mais restritivo não é mais seguro.** Uma checagem extra inventada por
   intuição pode ser um defeito de disponibilidade disfarçado de segurança.
2. **Isto só apareceu porque rodou.** A leitura do código dizia "está mais
   rigoroso, logo melhor". A execução disse "quebrou o caso comum".

### Sobre `*.a.exemplo.com` aceitar `b.a.exemplo.com`

Parece errado à primeira vista, mas é o comportamento do OpenSSL: com curinga
habilitado, ele compara a **parte fixa** do padrão (prefixo antes do `*`,
sufixo depois), sem exigir que o `*` cubra exatamente uma etiqueta.
Confirmado pelo próprio utilitário:

```
$ openssl verify -CAfile ca.pem -verify_hostname b.a.exemplo.com w2.pem
w2.pem: OK
```

`*.exemplo.com` aceitando `a.b.exemplo.com` **seria** errado, e o OpenSSL
recusa (o `*` casaria duas etiquetas). A expectativa do teste original estava
errada, não o OpenSSL.

## Falha fechada

`tls_load` exige `SSL_get0_param` **e** `X509_VERIFY_PARAM_set1_host`; se
qualquer um faltar, `https` fica indisponível com mensagem explícita. **Não**
existe caminho em que o cliente continue funcionando sem verificar o nome. O
custo: uma libssl anterior a 1.0.2 derruba todo `https` — degradação visível,
não silenciosa.

## Reproduzir

Ver `docs/toolchain-odin.md` para a toolchain. Depois:

1. CA de teste com `basicConstraints=critical,CA:TRUE`; instalar em
   `/usr/local/share/ca-certificates/` e rodar `update-ca-certificates`.
2. Certs com `subjectAltName=DNS:<nome>`, assinados por ela.
3. Servidor: `ThreadingHTTPServer` com socket embrulhado em `ssl.SSLContext`
   (single-thread trava o segundo caso).
4. `/etc/hosts` com os nomes → `127.0.0.1`.
5. Programa Odin importando `agnt_util`, chamando `http_do` com cada URL.
