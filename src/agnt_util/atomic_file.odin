package agnt_util

import "core:fmt"
import "core:os"
import "core:strings"

// Grava `data` em `path` de forma atômica: escreve em `<path>.tmp`, aplica
// `mode` (padrão `0600`) e substitui o destino via `os.rename`.
// Em caso de erro, devolve mensagem alocada em `allocator` (vazio = sucesso).
write_file_atomic :: proc(
	path: string,
	data: []byte,
	mode := os.Permissions{.Read_User, .Write_User},
	allocator := context.allocator,
) -> string {
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if write_err := os.write_entire_file(tmp, data); write_err != nil {
		return fmt.aprintf("não consegui escrever %s: %v", tmp, write_err, allocator = allocator)
	}
	_ = os.chmod(tmp, mode)
	if move_err := os.rename(tmp, path); move_err != nil {
		_ = os.remove(tmp)
		return fmt.aprintf("não consegui substituir %s: %v", path, move_err, allocator = allocator)
	}
	return ""
}
