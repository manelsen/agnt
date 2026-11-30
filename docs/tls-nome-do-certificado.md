# Verificação do nome no certificado TLS

Documento de medição. Tudo aqui foi **executado**, não deduzido. Data: 2026-11-28.

## O problema

`SSL_VERIFY_PEER` sozinho responde "este certificado foi assinado por uma CA em
que eu confio?". Ele **não** responde "este certificado é para o servidor com
quem eu estou falando?". Um certificado válido emitido para `outro.dominio`
passa nessa checagem quando o atacante controla o DNS/roteamento: a cadeia
está correta, o nome não.

A peça que falta é `X509_VERIFY_PARAM_set1_host(param, host, 0)`, chamada sobre
o param do `SSL` antes do handshake.

## Como foi medido

O alvo (o binário em Odin) não pôde ser executado neste ambiente: não há
`odin` instalado e a toolchain não é reinstalável (sem LLVM, `apt` bloqueado).
O substituto foi um programa em C (`.scratch`, descartável, não versionado) que
carrega `libssl`/`libcrypto` por `dlopen` e faz **exatamente a mesma sequência
de chamadas** do `tls.odin` + `http_client.odin`, contra servidores TLS locais
reais com certificados emitidos por uma CA de teste:

- `cert api.exemplo.com` / `outro.dominio` / `*.exemplo.com` / `*.a.exemplo.com`
- servidores em `127.0.0.1:4444..4447`, OpenSSL 3.0.20.

O que fica **sem prova**: o binário Odin em si (a tradução das chamadas para
as assinaturas do `bind`). O que fica provado: a sequência de chamadas e a
semântica do OpenSSL que ela usa.

## Resultado (matriz final)

| certificado apresentado | nome pedido | sem `set1_host` | com `set1_host` |
|---|---|---|---|
| `api.exemplo.com` | `api.exemplo.com` | aceito | **aceito** ✅ |
| `outro.dominio` | `api.exemplo.com` | **aceito** ❌ | **recusado** ✅ |
| `*.exemplo.com` | `api.exemplo.com` | aceito | **aceito** ✅ |
| `*.exemplo.com` | `a.b.exemplo.com` | aceito | **recusado** ✅ |
| `*.exemplo.com` | `exemplo.com` | aceito | **recusado** ✅ |
| `*.a.exemplo.com` | `b.a.exemplo.com` | aceito | aceito (correto) ✅ |

6/6. A primeira coluna "sem" mostra o buraco: qualquer certificado de CA
confiável era aceito, inclusive para um domínio completamente diferente.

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

Parece errado à primeira vista, mas é o comportamento especificado pelo
OpenSSL: com curinga habilitado, ele compara a **parte fixa** do padrão
(o prefixo antes do `*` e o sufixo depois), sem exigir que o `*` cubra
exatamente uma etiqueta. Confirmado pelo próprio utilitário:

```
$ openssl verify -CAfile ca.pem -verify_hostname b.a.exemplo.com q.pem
q.pem: OK                     # cert para *.a.exemplo.com
```

`*.exemplo.com` aceitando `a.b.exemplo.com` **seria** errado (o OpenSSL
recusa: o `*` casaria duas etiquetas). A expectativa do teste original estava
errada, não o OpenSSL. Se algum dia isso for considerado inaceitável, a
ferramenta certa é validar o padrão SAN por conta própria — não uma flag.

## Falha fechada

O carregamento (`tls_load`) exige `SSL_get0_param` **e**
`X509_VERIFY_PARAM_set1_host`; se qualquer um faltar, carrega-se nada e
`https` fica indisponível com a mensagem explícita ("libcrypto não encontrada
(necessária para verificar o nome do certificado)"). **Não** existe caminho em
que o cliente continue funcionando sem verificar o nome. O custo: uma libssl
antiga (sem `set1_host`, < 1.0.2) derruba todo `https` — é uma degradação
visível, não silenciosa.

## Reproduzir

O código de prova é descartável e não está versionado. A receita:

1. CA de teste: `openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -subj /CN=teste`
2. Certificados com `subjectAltName=DNS:<nome>` assinados por ela.
3. Servidor: `python3 -m http.server` com socket embrulhado em `ssl.SSLContext` (`ThreadingHTTPServer`, senão trava).
4. Cliente: `dlopen("libssl.so.3")`, `SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nil)`,
   `SSL_CTX_set_default_verify_paths`, `SSL_get0_param` + `set1_host`, `SSL_connect`.
5. Rodar com `SSL_CERT_FILE=/caminho/ca.pem`.
