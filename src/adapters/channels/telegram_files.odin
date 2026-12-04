package channels

import "../../agnt_util"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// Tipos de mídia que o Telegram coloca no Update. O JSON do Bot API usa
// exatamente estes nomes; campos ausentes viram zero.
Telegram_Document :: struct {
    file_id:   string,
    file_name: string,
    mime_type: string,
    file_size: int,
}

Telegram_Photo_Size :: struct {
    file_id:   string,
    file_size: int,
    width:     int,
    height:    int,
}

Telegram_Audio :: struct {
    file_id:   string,
    file_name: string,
    mime_type: string,
    file_size: int,
    duration:  int,
    title:     string,
    performer: string,
}

Telegram_Video :: struct {
    file_id:   string,
    file_name: string,
    mime_type: string,
    file_size: int,
    duration:  int,
    width:     int,
    height:    int,
}

Telegram_Voice :: struct {
    file_id:   string,
    mime_type: string,
    file_size: int,
    duration:  int,
}

Telegram_Animation :: struct {
    file_id:   string,
    file_name: string,
    mime_type: string,
    file_size: int,
    duration:  int,
}

// Limite do getFile no Bot API na nuvem. Um servidor Bot API local não tem
// este limite; o download local continua sendo aceito até este teto por
// enquanto, para não transformar um anexo em consumo de memória sem controle.
TELEGRAM_MAX_FILE_SIZE :: 20 * 1024 * 1024

Telegram_File_Info :: struct {
    file_id:   string,
    file_name: string,
    mime_type: string,
    file_size: int,
}

GetFile_Response :: struct {
    ok:          bool,
    description: string,
    result: struct {
        file_id:   string,
        file_path: string,
        file_size: int,
    },
}

get_file_response_destroy :: proc(r: ^GetFile_Response) {
    if len(r.description) > 0 do delete(r.description)
    if len(r.result.file_id) > 0 do delete(r.result.file_id)
    if len(r.result.file_path) > 0 do delete(r.result.file_path)
    r^ = {}
}

telegram_audio_destroy :: proc(a: ^Telegram_Audio) {
    if len(a.file_id) > 0 do delete(a.file_id)
    if len(a.file_name) > 0 do delete(a.file_name)
    if len(a.mime_type) > 0 do delete(a.mime_type)
    if len(a.title) > 0 do delete(a.title)
    if len(a.performer) > 0 do delete(a.performer)
    a^ = {}
}

telegram_video_destroy :: proc(v: ^Telegram_Video) {
    if len(v.file_id) > 0 do delete(v.file_id)
    if len(v.file_name) > 0 do delete(v.file_name)
    if len(v.mime_type) > 0 do delete(v.mime_type)
    v^ = {}
}

telegram_voice_destroy :: proc(v: ^Telegram_Voice) {
    if len(v.file_id) > 0 do delete(v.file_id)
    if len(v.mime_type) > 0 do delete(v.mime_type)
    v^ = {}
}

telegram_animation_destroy :: proc(a: ^Telegram_Animation) {
    if len(a.file_id) > 0 do delete(a.file_id)
    if len(a.file_name) > 0 do delete(a.file_name)
    if len(a.mime_type) > 0 do delete(a.mime_type)
    a^ = {}
}

// Libera todas as strings alocadas pelo unmarshal da mensagem.
telegram_message_destroy :: proc(m: ^Telegram_Message) {
    if len(m.text) > 0 do delete(m.text)
    if len(m.caption) > 0 do delete(m.caption)

    if len(m.document.file_id) > 0 do delete(m.document.file_id)
    if len(m.document.file_name) > 0 do delete(m.document.file_name)
    if len(m.document.mime_type) > 0 do delete(m.document.mime_type)

    for &p in m.photo {
        if len(p.file_id) > 0 do delete(p.file_id)
    }
    delete(m.photo)

    telegram_audio_destroy(&m.audio)
    telegram_video_destroy(&m.video)
    telegram_voice_destroy(&m.voice)
    telegram_animation_destroy(&m.animation)
}

telegram_file_info :: proc(m: Telegram_Message) -> (Telegram_File_Info, bool) {
    if len(m.document.file_id) > 0 {
        name := m.document.file_name
        if len(name) == 0 do name = "documento.bin"
        mime := m.document.mime_type
        if len(mime) == 0 do mime = "application/octet-stream"
        return {m.document.file_id, name, mime, m.document.file_size}, true
    }

    if len(m.photo) > 0 {
        best := 0
        for i in 1 ..< len(m.photo) {
            if m.photo[i].file_size > m.photo[best].file_size do best = i
        }
        p := m.photo[best]
        return {p.file_id, "foto.jpg", "image/jpeg", p.file_size}, true
    }

    if len(m.audio.file_id) > 0 {
        name := m.audio.file_name
        if len(name) == 0 do name = "audio.mp3"
        mime := m.audio.mime_type
        if len(mime) == 0 do mime = "audio/mpeg"
        return {m.audio.file_id, name, mime, m.audio.file_size}, true
    }

    if len(m.video.file_id) > 0 {
        name := m.video.file_name
        if len(name) == 0 do name = "video.mp4"
        mime := m.video.mime_type
        if len(mime) == 0 do mime = "video/mp4"
        return {m.video.file_id, name, mime, m.video.file_size}, true
    }

    if len(m.voice.file_id) > 0 {
        mime := m.voice.mime_type
        if len(mime) == 0 do mime = "audio/ogg"
        return {m.voice.file_id, "voz.ogg", mime, m.voice.file_size}, true
    }

    if len(m.animation.file_id) > 0 {
        name := m.animation.file_name
        if len(name) == 0 do name = "animacao.mp4"
        mime := m.animation.mime_type
        if len(mime) == 0 do mime = "video/mp4"
        return {m.animation.file_id, name, mime, m.animation.file_size}, true
    }

    return {}, false
}

// Nome de arquivo seguro: sem diretório, sem separador, sem controle.
filename_safe :: proc(name, fallback: string) -> string {
    base := filepath.base(name)
    b := strings.builder_make()
    for i in 0 ..< len(base) {
        c := base[i]
        switch {
        case c == '/' || c == '\\' || c == ':' || c < 32 || c == 127:
            strings.write_byte(&b, '_')
        case:
            strings.write_byte(&b, c)
        }
    }
    if len(base) == 0 || base == "." || base == ".." {
        strings.write_string(&b, fallback)
    }
    return strings.to_string(b)
}

telegram_get_file_path :: proc(s: ^Telegram_Channel, file_id: string) -> (string, bool) {
    escaped := agnt_util.json_escape(file_id)
    defer delete(escaped)
    payload := fmt.aprintf(`{{"file_id": "%s"}}`, escaped)
    defer delete(payload)

    url := strings.concatenate({s.api_base, s.token, "/getFile"})
    defer delete(url)

    resp, http_err := agnt_util.http_do({
        method  = "POST",
        url     = url,
        body    = payload,
        timeout = 30 * time.Second,
        headers = []agnt_util.Header{{"Content-Type", "application/json"}},
    })
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        fmt.printf("[Telegram] getFile falhou (rede): %v\n", http_err)
        return "", false
    }
    if resp.status >= 400 {
        fmt.printf("[Telegram] getFile falhou (HTTP %d)\n", resp.status)
        return "", false
    }

    data: GetFile_Response
    parse_err := json.unmarshal(resp.body, &data)
    defer get_file_response_destroy(&data)
    if parse_err != nil {
        fmt.println("[Telegram] getFile retornou JSON inválido.")
        return "", false
    }
    if !data.ok || len(data.result.file_path) == 0 {
        fmt.printf("[Telegram] getFile recusado: %s\n", data.description)
        return "", false
    }
    return strings.clone(data.result.file_path), true
}

telegram_file_url :: proc(s: ^Telegram_Channel, file_path: string) -> string {
    base := s.api_base
    if strings.has_suffix(base, "/bot") do base = base[:len(base) - 4]
    return strings.concatenate({base, "/file/bot", s.token, "/", file_path})
}

// Baixa e grava direto no destino. Para um Bot API local, `file_path` é um
// caminho absoluto no host; não há URL nem token nesse caminho.
telegram_download_to :: proc(
    s: ^Telegram_Channel,
    file_path: string,
    dest: string,
    max_size: int,
) -> (ok: bool, reason: string) {
    if len(file_path) > 0 && file_path[0] == '/' {
        // Stat antes de ler: um arquivo local maior que o teto não pode ser
        // carregado inteiro só para ser recusado depois.
        if info, stat_err := os.stat(file_path, context.allocator); stat_err == nil {
            defer os.file_info_delete(info, context.allocator)
            if info.size > i64(max_size) {
                return false, fmt.aprintf("arquivo maior que %d MB", max_size / (1024 * 1024))
            }
        }
        data, read_err := os.read_entire_file(file_path, context.allocator)
        if read_err != nil {
            return false, fmt.aprintf("leitura local: %v", read_err)
        }
        defer delete(data)
        if len(data) > max_size do return false, fmt.aprintf("arquivo maior que %d MB", max_size / (1024 * 1024))
        if write_err := os.write_entire_file(dest, data); write_err != nil {
            return false, fmt.aprintf("gravação: %v", write_err)
        }
        return true, ""
    }

    url := telegram_file_url(s, file_path)
    defer delete(url)

    resp, http_err := agnt_util.http_do({
        method  = "GET",
        url     = url,
        timeout = 120 * time.Second,
    })
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        return false, fmt.aprintf("download: %v", http_err)
    }
    if resp.status != 200 {
        return false, fmt.aprintf("download HTTP %d", resp.status)
    }
    if len(resp.body) > max_size do return false, fmt.aprintf("arquivo maior que %d MB", max_size / (1024 * 1024))
    if write_err := os.write_entire_file(dest, resp.body); write_err != nil {
        return false, fmt.aprintf("gravação: %v", write_err)
    }
    return true, ""
}

// Anexa a descrição do arquivo ao texto do turno. Retorna true mesmo quando o
// download falha: o usuário precisa saber que o anexo existiu.
telegram_append_file :: proc(
    s: ^Telegram_Channel,
    out: ^strings.Builder,
    info: Telegram_File_Info,
    caption: string,
) -> bool {
    if len(info.file_id) == 0 do return false
    if len(s.workspace_path) == 0 {
        strings.write_string(out, "\n[Arquivo recebido, mas sem workspace para salvar]")
        return true
    }
    safe := filename_safe(info.file_name, "arquivo")
    defer delete(safe)

    if info.file_size > TELEGRAM_MAX_FILE_SIZE {
        fmt.sbprintf(out, "\n[Arquivo recusado: %d MB; limite %d MB]\nnome: %s\n",
            info.file_size / (1024 * 1024), TELEGRAM_MAX_FILE_SIZE / (1024 * 1024), safe)
        return true
    }

    file_path, got_path := telegram_get_file_path(s, info.file_id)
    if !got_path {
        fmt.sbprintf(out, "\n[Arquivo recebido, getFile falhou]\nnome: %s\n", safe)
        return true
    }
    defer delete(file_path)
    filename := fmt.aprintf("%d_%s", time.now()._nsec, safe)
    defer delete(filename)

    dir, _ := filepath.join({s.workspace_path, "downloads/telegram"}, context.allocator)
    defer delete(dir)
    if err := os.make_directory_all(dir); err != nil && err != .Exist {
        fmt.sbprintf(out, "\n[Arquivo recebido, não consegui criar downloads/telegram: %v]\nnome: %s\n", err, safe)
        return true
    }

    dest, _ := filepath.join({dir, filename}, context.allocator)
    defer delete(dest)

    saved, reason := telegram_download_to(s, file_path, dest, TELEGRAM_MAX_FILE_SIZE)
    if !saved {
        defer if len(reason) > 0 do delete(reason)
        fmt.sbprintf(out, "\n[Arquivo recebido, download falhou]\nnome: %s\nmotivo: %s\n", safe, reason)
        return true
    }
    if len(reason) > 0 do delete(reason)

    fmt.sbprintf(out, "\n[Arquivo recebido]\nnome: %s\ntipo: %s\ntamanho: %d B\ncaminho: downloads/telegram/%s\n",
        safe, info.mime_type, info.file_size, filename)
    if len(caption) > 0 {
        fmt.sbprintf(out, "legenda: %s\n", caption)
    }
    return true
}
