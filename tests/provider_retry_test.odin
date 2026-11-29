package tests

import "core:testing"
import "core:time"

import providers "../src/adapters/providers"

// --- Política de retry do provider ---
//
// Antes: um 429 transitório derrubava o turno inteiro. A regra implementada é
// "só retenta o que é transitório", e é isso que estes testes fixam.

@(test)
test_retry_transitorios_sao_retentados :: proc(t: ^testing.T) {
    // Códigos HTTP transitórios.
    for status in ([]int{408, 425, 429, 500, 502, 503, 504}) {
        testing.expectf(t, providers.classify_retryable(status, 0), "HTTP %d deveria retentar", status)
    }
    // Falhas de rede do curl: DNS, conexão recusada, timeout, TLS, resposta vazia.
    for code in ([]int{6, 7, 28, 35, 52, 56}) {
        testing.expectf(t, providers.classify_retryable(0, code), "curl %d deveria retentar", code)
    }
}

@(test)
test_retry_erros_permanentes_nao_sao_retentados :: proc(t: ^testing.T) {
    // Insistir em 401/403/400 só gasta tempo e polui o log.
    for status in ([]int{400, 401, 403, 404, 422}) {
        testing.expectf(t, !providers.classify_retryable(status, 0), "HTTP %d não deveria retentar", status)
    }
    // curl 1 (protocolo), 2 (uso indevido), 3 (URL malformada).
    for code in ([]int{1, 2, 3}) {
        testing.expectf(t, !providers.classify_retryable(0, code), "curl %d não deveria retentar", code)
    }
}

@(test)
test_retry_backoff_cresce_e_tem_teto :: proc(t: ^testing.T) {
    policy := providers.Retry_Policy {
        max_attempts = 5,
        base_delay   = 100 * time.Millisecond,
        max_delay    = 500 * time.Millisecond,
    }

    // A curva dobra a cada tentativa; o jitter de ±25% desloca cada valor.
    // Aqui a asserção é sobre a faixa, não sobre o valor exato —— é o que o
    // código de fato garante.
    d1 := providers.retry_delay(policy, 1, 0)
    d2 := providers.retry_delay(policy, 2, 0)
    d3 := providers.retry_delay(policy, 3, 0)
    testing.expectf(t, d1 >= 75 * time.Millisecond && d1 <= 125 * time.Millisecond, "d1=%v", d1)
    testing.expectf(t, d2 >= 150 * time.Millisecond && d2 <= 250 * time.Millisecond, "d2=%v", d2)
    testing.expectf(t, d3 >= 300 * time.Millisecond && d3 <= 500 * time.Millisecond, "d3=%v", d3)
    // E cresce de forma monotônica.
    testing.expect(t, d2 > d1 && d3 > d2)

    // Teto respeitado mesmo com muitas tentativas.
    for attempt in 1..=10 {
        d := providers.retry_delay(policy, attempt, 0)
        testing.expectf(t, d <= policy.max_delay, "tentativa %d excedeu o teto: %v", attempt, d)
    }
}

@(test)
test_retry_jitter_fica_na_faixa :: proc(t: ^testing.T) {
    policy := providers.Retry_Policy {
        max_attempts = 3,
        base_delay   = 1000 * time.Millisecond,
        max_delay    = 30 * time.Second,
    }
    // ±25% de 1000 ms = [750, 1250].
    for seed in ([]u64{0, 1, 137, 999, 123456789}) {
        d := providers.retry_delay(policy, 1, seed)
        testing.expectf(t, d >= 750 * time.Millisecond && d <= 1250 * time.Millisecond,
            "seed %d produziu %v fora da faixa", seed, d)
    }
}

@(test)
test_retry_after_do_servidor :: proc(t: ^testing.T) {
    headers := "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Type: application/json\r\n"
    testing.expect_value(t, providers.parse_retry_after(headers), 7 * time.Second)

    // Sem o cabeçalho: 0, para o chamador usar o backoff padrão.
    testing.expect_value(t, providers.parse_retry_after("HTTP/1.1 500 Oops\r\n"), time.Duration(0))
    // Valor inválido não derruba nada.
    testing.expect_value(t, providers.parse_retry_after("Retry-After: logo mais\r\n"), time.Duration(0))
}
