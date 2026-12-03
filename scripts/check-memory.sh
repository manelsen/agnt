#!/usr/bin/env bash
# Gate de memória do RFC 006.
#
# Roda o compilador com vet/strict-style, a suíte normal com o leak detector do
# `odin test` e um recorte ASan focado nos testes de ownership. O recorte evita
# o teste de OAuth sensível a tempo que é intermitente sob ASan.
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -f build/libagnt_tls.a ] || [ ! -f build/libsqlite3.a ]; then
	echo "[gate] construindo dependências C vendorizadas..." >&2
	./scripts/build-deps.sh glibc
fi

odin check src -vet -strict-style
odin test tests
odin test tests -sanitize:address \
	-define:ODIN_TEST_NAMES=tests.test_http_redirect_absoluto_sem_uaf,tests.test_url_resolve_absoluto_aloca_resultado,tests.test_http_redirect_libera_headers_e_resposta,tests.test_temp_file_destroy_usa_alocador_do_make,tests.test_cofre_chave_truncada_sem_double_free,tests.test_exec_tools_destroy_unico,tests.test_workspace_tools_destroy_libera_data_e_array,tests.test_web_tools_destroy_libera_data_e_array,tests.test_delegation_tools_destroy_unico,tests.test_memory_tools_destroy_libera_data_e_array,tests.test_tools_de_memoria_liberam_argumentos,tests.test_workspace_tools_liberam_argumentos,tests.test_web_fetch_libera_em_erro,tests.test_memory_entries_destroy,tests.test_memory_db_nil_guardas,tests.test_mcp_pending_timeout,tests.test_mcp_reconexao_catalogo,tests.test_mcp_stdio_linha_liberada,tests.test_mcp_server_usa_heap_para_estado_cross_thread,tests.test_oauth_dois_refreshes,tests.test_agent_comandos_sem_vazamento,tests.test_agent_limite_tools_libera_reply,tests.test_schedule_destroy_durante_poll,tests.test_telegram_response_destroy,tests.test_sse_erro_parcial,tests.test_tool_runner_1000_calls_sem_vazamento
