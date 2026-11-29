# Testes

Suíte automatizada do Agnt, escrita com o `core:testing` do Odin. Não usa
rede: os casos de web rodam contra amostras de HTML embutidas.

```bash
odin test tests
```

O runner de testes do Odin também rastreia vazamento de memória por teste; um
`+++ leak` na saída indica alocação sem `delete`.

> **Vazamentos conhecidos da stdlib:** os testes de `json`/MCP ainda mostram
> alguns `+++ leak` de 2–17 B vindos de `core:encoding/json`
> (`unmarshal_map_key`, `unmarshal_json_value`). São internos da biblioteca,
> não do Agnt: onde o resultado importa (config e resultados de tool) o código
> usa `json.parse` + destruição manual e não vaza nada.

## Cobertura

| Arquivo | O que cobre |
| --- | --- |
| `html_test.odin` | entidades HTML (nomeadas/numéricas), remoção de tags/scripts/estilos, HTML malformado, colapso de espaços, url encode/decode e regressão de NUL no resultado |
| `web_test.odin` | extração de resultados do DuckDuckGo (título, URL decodificada, snippet, entidade), HTML truncado, `clean_search_url`, derivação da URL de `/models` |
| `sse_test.odin` | parser de streaming: eventos completos, eventos picados byte a byte, `[DONE]`, junk/`content:null` |
| `mcp_test.odin` | JSON-RPC 2.0 (encode/decode/erro), `tools/call` (`extract_call_text`, `isError`), config `mcp.json` com allowlist, escolha de transporte (`command` vs `url`, entradas ambíguas descartadas), extração de eventos SSE, prefixo `mcp__servidor__tool` e as peças do OAuth (parse de `WWW-Authenticate`, percent-encoding, PKCE S256 contra o vetor do RFC 7636, query string, montagem de URLs) |
| `mcp_integration_test.odin` | servidores MCP reais: stdio (`tests/fake_stdio_mcp.py`: handshake, `tools/list`, `tools/call`, `isError`, argumentos inválidos, comando inexistente) e Streamable HTTP (`tests/fake_http_mcp.py`: `Mcp-Session-Id`, resposta JSON no initialize, resposta SSE em `tools/list`/`tools/call`, erro JSON-RPC e porta fechada). Cada test HTTP sobe o seu próprio servidor em porta exclusiva. OAuth 2.1 de ponta a ponta com `tests/fake_oauth_mcp.py`: descoberta de metadados, DCR, PKCE, troca de código, reuso do token salvo, refresh e o modo sem DCR (client pré-registrado, como o Figma remoto). O navegador é substituído por `tests/fake_browser.sh` via `AGNT_OAUTH_BROWSER` |
| `memory_test.odin` | SQLite real em diretório temporário: store/update idempotente, recall por palavras, ausência de falso positivo, grafo (`connect`/`trace`), dump e `query_terms` |
