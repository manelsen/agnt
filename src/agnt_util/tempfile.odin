package agnt_util

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

// Arquivo temporário seguro.
//
// O padrão anterior (`/tmp/agnt_req_<nanossegundos>`) tinha três problemas:
// nome previsível (dá para pré-criar um symlink e forçar escrita arbitrária),
// modo 0644 (qualquer usuário lê o histórico inteiro da conversa) e ausência
// de `O_EXCL` (sobrescreve o que estiver lá).
//
// Aqui o nome vem de `mkstemp` (aleatório + O_EXCL + 0600), que é atômico: ou
// cria um arquivo novo que só o dono abre, ou falha.

Temp_File :: struct {
    path: string, // alocado; liberar com `temp_file_destroy`
    file: ^os.File,
    // Alocador que criou `path`. Guardado na estrutura para o destroy liberar
    // com o mesmo alocador, e não com o `context.allocator` de quem chama.
    allocator: mem.Allocator,
}

// Cria um temporário com prefixo dado (ex.: "agnt_req"). O sufixo é aleatório.
temp_file_make :: proc(prefix: string, allocator := context.allocator) -> (tf: Temp_File, ok: bool) {
    dir, dir_err := os.temp_directory(allocator)
    if dir_err != nil do return {}, false
    defer delete(dir, allocator)

    // `mkstemp` exige que a string termine em "XXXXXX".
    pattern := strings.concatenate({dir, "/", prefix, "_XXXXXX"}, allocator)
    defer delete(pattern, allocator)

    cstr := strings.clone_to_cstring(pattern, allocator)
    defer delete(cstr, allocator)

    fd := posix.mkstemp(cstr)
    if fd == posix.FD(-1) do return {}, false

    // `mkstemp` já cria 0600; reforçar protege contra umask exótico.
    _ = posix.fchmod(fd, {.IRUSR, .IWUSR})

    tf.path = strings.clone_from_cstring(cstr, allocator)
    tf.allocator = allocator
    // `new_file` assume a posse do fd (mesmo caminho usado por `os.pipe`).
    tf.file = os.new_file(uintptr(fd), tf.path)
    if tf.file == nil {
        _ = posix.close(fd)
        _ = os.remove(tf.path)
        delete(tf.path, allocator)
        return {}, false
    }
    return tf, true
}


// Escreve tudo e **fecha** o arquivo (o chamador costuma passá-lo ao curl).
temp_file_write :: proc(tf: ^Temp_File, data: []byte) -> bool {
    if tf == nil || tf.file == nil do return false
    n, err := os.write(tf.file, data)
    if err != nil || n != len(data) do return false
    return true
}

temp_file_close :: proc(tf: ^Temp_File) {
    if tf == nil || tf.file == nil do return
    _ = os.close(tf.file)
    tf.file = nil
}

temp_file_destroy :: proc(tf: ^Temp_File) {
    if tf == nil do return
    temp_file_close(tf)
    if len(tf.path) > 0 {
        _ = os.remove(tf.path)
        allocator := tf.allocator
        if allocator.procedure == nil do allocator = context.allocator
        delete(tf.path, allocator)
        tf.path = ""
    }
    tf.allocator = {}
}

// Atalho para o caso comum: cria, escreve, fecha e devolve só o caminho.
// Quem chama fica responsável por `os.remove` e `delete(path)`.
temp_file_write_once :: proc(prefix: string, data: []byte, allocator := context.allocator) -> (path: string, ok: bool) {
    tf, created := temp_file_make(prefix, allocator)
    if !created do return "", false

    if !temp_file_write(&tf, data) {
        temp_file_destroy(&tf)
        return "", false
    }
    temp_file_close(&tf)
    return tf.path, true
}
