package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:sys/linux"

// OAuth em ambiente sem navegador.
//
// O fluxo de callback (`oauth.odin`) assume que o navegador do usuário está na
// MESMA máquina: escuta em 127.0.0.1:33418 e espera o redirect chegar ali. Em
// VPS isso não acontece — o navegador está no notebook, o redirect vai para o
// loopback do notebook, e o agente espera 300 s por nada.
//
// Dois modos resolvem:
//
//   paste  — o usuário abre a URL onde tiver navegador, autoriza, e cola de
//            volta a URL de retorno (que vai falhar na tela dele: nada escuta
//            naquele 127.0.0.1). Funciona com qualquer servidor que aceite
//            redirect de loopback.
//   device — RFC 8628: o servidor mostra um código curto, o usuário digita em
//            outra máquina, o agente faz polling do token endpoint. Só existe
//            quando o servidor anuncia `device_authorization_endpoint`.
//
// Ver docs/RFC-004-oauth-headless.md.

OAuth_Mode :: enum {
    Auto,
    Callback,
    Paste,
    Device,
}

oauth_mode_name :: proc(mode: OAuth_Mode) -> string {
    switch mode {
    case .Auto:     return "auto"
    case .Callback: return "callback"
    case .Paste:    return "paste"
    case .Device:   return "device"
    }
    return "auto"
}

oauth_mode_from_env :: proc() -> OAuth_Mode {
    raw, has := os.lookup_env_alloc("AGNT_OAUTH_MODE", context.temp_allocator)
    if !has do return .Auto
    switch strings.to_lower(strings.trim_space(raw)) {
    case "", "auto":
        return .Auto
    case "callback", "browser", "local":
        return .Callback
    case "paste", "manual", "copy":
        return .Paste
    case "device", "device_code":
        return .Device
    }
    fmt.printf("[OAuth] AGNT_OAUTH_MODE=%q não reconhecido; usando 'auto'.\n", raw)
    return .Auto
}

// Resolve `auto` olhando o ambiente. Critério, em ordem:
//
//  1. sem `DISPLAY` e sem `WAYLAND_DISPLAY` → não há navegador aqui → `paste`;
//  2. com display, mas sem `xdg-open`/`open` no PATH → `paste`;
//  3. caso contrário, o fluxo de callback de sempre.
//
// `paste` e não `device` porque device só existe se o servidor anunciar; a
// escolha de device acontece depois, na hora de montar a requisição.
oauth_mode_resolve :: proc(mode: OAuth_Mode) -> OAuth_Mode {
    if mode != .Auto do return mode

    _, has_display := os.lookup_env_alloc("DISPLAY", context.temp_allocator)
    _, has_wayland := os.lookup_env_alloc("WAYLAND_DISPLAY", context.temp_allocator)
    if !has_display && !has_wayland do return .Paste

    if _, found := look_path("xdg-open"); found do return .Callback
    if _, found := look_path("open"); found do return .Callback
    return .Paste
}

look_path :: proc(name: string) -> (path: string, found: bool) {
    env_path, has := os.lookup_env_alloc("PATH", context.temp_allocator)
    if !has do return "", false
    rest := env_path
    for len(rest) > 0 {
        sep := strings.index_byte(rest, ':')
        dir := rest
        if sep >= 0 {
            dir = rest[:sep]
            rest = rest[sep + 1:]
        } else {
            rest = ""
        }
        if len(dir) == 0 do dir = "."
        candidate := strings.concatenate({dir, "/", name}, context.temp_allocator)
        if info, err := os.stat(candidate, context.temp_allocator); err == nil && info.size > 0 {
            return candidate, true
        }
    }
    return "", false
}

// --- prazo em segundos, com sufixo ---

// `AGNT_OAUTH_TIMEOUT` era lido com `strconv_port`, que é um parser de PORTA:
// `"10m"` virava 10 (segundos), e o usuário que pedia 10 minutos ganhava 10 s.
// Aceita `300`, `300s`, `10m`, `1h`. Inválido: aviso e padrão — errar para o
// lado do padrão é melhor que errar para o lado de zero.
parse_seconds :: proc(raw: string, default_value: int) -> int {
    text := strings.trim_space(raw)
    if len(text) == 0 do return default_value

    multiplier := 1
    last := text[len(text) - 1]
    switch last {
    case 's', 'S':
        text = text[:len(text) - 1]
    case 'm', 'M':
        multiplier = 60
        text = text[:len(text) - 1]
    case 'h', 'H':
        multiplier = 3600
        text = text[:len(text) - 1]
    }

    if len(text) == 0 do return default_value
    for c in text {
        if c < '0' || c > '9' {
            fmt.printf("[OAuth] timeout inválido (%q); usando %d s.\n", raw, default_value)
            return default_value
        }
    }
    value, ok := strconv.parse_int(text)
    if !ok || value <= 0 {
        fmt.printf("[OAuth] timeout inválido (%q); usando %d s.\n", raw, default_value)
        return default_value
    }
    return value * multiplier
}

oauth_timeout_seconds :: proc() -> int {
    if raw, has := os.lookup_env_alloc("AGNT_OAUTH_TIMEOUT", context.temp_allocator); has {
        return parse_seconds(raw, OAUTH_TIMEOUT)
    }
    return OAUTH_TIMEOUT
}

// --- paste-URL ---

// Interpreta o que o usuário colou no terminal. Aceita, nesta ordem:
//
//   1. a URL de retorno inteira   http://127.0.0.1:33418/callback?code=..&state=..
//   2. só a query                 code=..&state=..
//   3. só o código                abc123
//
// O caso 3 existe porque terminal quebra linha e a colagem perde o começo com
// frequência. Devolve `state` quando houver: o chamador compara com o `state`
// gerado e recusa colagem de outra sessão.
parse_pasted_redirect :: proc(raw_input: string) -> (code: string, state: string, ok: bool) {
    text := strings.trim_space(raw_input)
    // Terminal costuma colar com aspas quando o usuário copia do navegador.
    if len(text) >= 2 && (text[0] == '"' || text[0] == '\'') && text[len(text) - 1] == text[0] {
        text = text[1:len(text) - 1]
    }
    if len(text) == 0 do return "", "", false

    query := ""
    if q := strings.index_byte(text, '?'); q >= 0 {
        query = text[q + 1:]
    } else if strings.contains(text, "=") {
        query = text
    }

    if len(query) > 0 {
        // Fragmento (`#...`) não faz parte da query string.
        if hash := strings.index_byte(query, '#'); hash >= 0 do query = query[:hash]

        code_value := query_param(query, "code")
        if len(code_value) > 0 {
            return code_value, query_param(query, "state"), true
        }
        // URL de erro (`error=access_denied`) não tem code: reportar.
        if err_value := query_param(query, "error"); len(err_value) > 0 {
            fmt.printf("[OAuth] autorização negada: %s\n", err_value)
            delete(err_value)
            return "", "", false
        }
        if len(code_value) > 0 do delete(code_value)
        return "", "", false
    }

    // Nem URL nem query: tratar como o código puro, se for um token plausível.
    for c in transmute([]u8)text {
        if !is_code_byte(c) do return "", "", false
    }
    return strings.clone(text), "", true
}

is_code_byte :: proc(c: u8) -> bool {
    switch c {
    case 'a'..='z', 'A'..='Z', '0'..='9', '-', '_', '.', '~', '+', '/', '=':
        return true
    }
    return false
}

// --- device code (RFC 8628) ---

Device_Authorization :: struct {
    device_code:               string,
    user_code:                 string,
    verification_uri:          string,
    verification_uri_complete: string,
    expires_in:                int,
    interval:                  int, // segundos entre polls
}

device_authorization_destroy :: proc(a: ^Device_Authorization) {
    if len(a.device_code) > 0 do delete(a.device_code)
    if len(a.user_code) > 0 do delete(a.user_code)
    if len(a.verification_uri) > 0 do delete(a.verification_uri)
    if len(a.verification_uri_complete) > 0 do delete(a.verification_uri_complete)
    a^ = {}
}

// Lê a resposta do `device_authorization_endpoint`. Função pura sobre o JSON:
// testável sem servidor.
read_device_authorization :: proc(obj: json.Object) -> (auth: Device_Authorization, ok: bool) {
    auth.device_code = json_string_field(obj, "device_code")
    auth.user_code = json_string_field(obj, "user_code")
    auth.verification_uri = json_string_field(obj, "verification_uri")
    auth.verification_uri_complete = json_string_field(obj, "verification_uri_complete")

    if v, has := obj["expires_in"]; has {
        #partial switch n in v {
        case json.Integer: auth.expires_in = int(n)
        case json.Float:   auth.expires_in = int(n)
        }
    }
    if v, has := obj["interval"]; has {
        #partial switch n in v {
        case json.Integer: auth.interval = int(n)
        case json.Float:   auth.interval = int(n)
        }
    }
    // Padrões da RFC: sem `interval`, 5 s; o servidor costuma mandar 5.
    if auth.interval <= 0 do auth.interval = 5
    if auth.expires_in <= 0 do auth.expires_in = 900

    ok = len(auth.device_code) > 0 && len(auth.user_code) > 0
    if !ok {
        device_authorization_destroy(&auth)
        return {}, false
    }
    return auth, true
}

// Próximo intervalo de poll. A RFC manda dobrar em `slow_down`; ignorar isso
// faz o servidor devolver `access_denied` e o fluxo morrer.
device_poll_interval :: proc(auth: Device_Authorization, previous: int, slow_down: bool) -> int {
    base := auth.interval > 0 ? auth.interval : 5
    if previous <= 0 do return base
    if slow_down do return previous * 2
    return previous
}

// Mensagem ao usuário. Separada para o teste conferir que código e URL
// aparecem — é a única coisa que a pessoa tem para agir.
device_instructions :: proc(auth: Device_Authorization) -> string {
    if len(auth.verification_uri_complete) > 0 {
        return fmt.aprintf(
            "[OAuth] Em qualquer dispositivo, abra:\n        %s\n        e confirme o código %s (expira em %d s).",
            auth.verification_uri_complete, auth.user_code, auth.expires_in)
    }
    return fmt.aprintf(
        "[OAuth] Em qualquer dispositivo, abra:\n        %s\n        e digite o código %s (expira em %d s).",
        auth.verification_uri, auth.user_code, auth.expires_in)
}

// --- leitura de linha no terminal, com prazo ---

// Lê uma linha do stdin respeitando prazo. Usado no modo `paste`: sem prazo, um
// `systemctl start` sem terminal fica pendurado para sempre.
//
// Implementação: `poll(2)` no fd 0 em fatias de 200 ms, até o prazo. Ler o fd
// inteiro de uma vez (o que o CLI faz) não serve aqui porque bloquearia.
read_line_with_timeout :: proc(prompt: string, timeout_s: int) -> (line: string, ok: bool) {
    fmt.print(prompt)

    wait_s := timeout_s > 0 ? timeout_s : OAUTH_TIMEOUT
    deadline := time.time_add(time.now(), time.Duration(wait_s) * time.Second)

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    buf: [1]u8
    for {
        if time.diff(time.now(), deadline) <= 0 do break
        ready, _ := stdin_readable(200)
        if !ready do continue

        n, read_err := os.read(os.stdin, buf[:])
        if n == 0 || read_err != nil {
            // EOF (stdin fechado, sinal, systemd sem terminal): não é sucesso.
            return "", false
        }
        if buf[0] == '\n' {
            return strings.clone(strings.to_string(sb)), true
        }
        if buf[0] != '\r' do strings.write_byte(&sb, buf[0])
    }

    fmt.println("\n[OAuth] tempo esgotado esperando a URL de retorno.")
    return "", false
}

// `poll(2)` no stdin. Mesmo padrão de `wait_readable` do transporte stdio: o
// core:os não expõe leitura com timeout.
@(private)
stdin_readable :: proc(timeout_ms: int) -> (ready: bool, err: bool) {
    fd := linux.Fd(os.fd(os.stdin))
    fds := []linux.Poll_Fd{ {fd = fd, events = {.IN, .HUP}} }
    n, errno := linux.poll(fds, i32(timeout_ms))
    for errno == .EINTR {
        n, errno = linux.poll(fds, i32(timeout_ms))
    }
    if errno != nil do return false, true
    if n <= 0 do return false, false
    return fds[0].revents >= {.IN}, false
}
