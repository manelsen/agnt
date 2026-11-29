# Testes

Suíte automatizada do Agnt, escrita com o `core:testing` do Odin. Não usa
rede: os casos de web rodam contra amostras de HTML embutidas.

```bash
odin test tests
```

O runner de testes do Odin também rastreia vazamento de memória por teste; um
`+++ leak` na saída indica alocação sem `delete`.

## Cobertura

| Arquivo | O que cobre |
| --- | --- |
| `html_test.odin` | entidades HTML (nomeadas/numéricas), remoção de tags/scripts/estilos, HTML malformado, colapso de espaços, url encode/decode e regressão de NUL no resultado |
| `web_test.odin` | extração de resultados do DuckDuckGo (título, URL decodificada, snippet, entidade), HTML truncado, `clean_search_url`, derivação da URL de `/models` |
| `sse_test.odin` | parser de streaming: eventos completos, eventos picados byte a byte, `[DONE]`, junk/`content:null` |
| `memory_test.odin` | SQLite real em diretório temporário: store/update idempotente, recall por palavras, ausência de falso positivo, grafo (`connect`/`trace`), dump e `query_terms` |
