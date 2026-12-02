package agnt_util

import "core:os"
import "core:path/filepath"
import "core:strings"

// Procura um executável `name` no `PATH` (ignorando diretórios e arquivos vazios).
find_in_path :: proc(name: string, allocator := context.allocator) -> (path: string, found: bool) {
	env_path, has_path := os.lookup_env("PATH", context.temp_allocator)
	if !has_path do return "", false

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
		if info, err := os.stat(candidate, context.temp_allocator); err == nil {
			if info.size > 0 && !path_is_directory(candidate) {
				return strings.clone(candidate, allocator), true
			}
		}
	}
	return "", false
}

@(private = "file")
path_is_directory :: proc(path: string) -> bool {
	handle, open_err := os.open(path)
	if open_err != nil do return false
	defer os.close(handle)
	_, read_err := os.read_dir(handle, 0, context.temp_allocator)
	return read_err == nil
}

// Regra única de estado (RFC 002 §2.3): `AGNT_HOME` manda; senão `$HOME/.agnt`.
resolve_state_root :: proc(allocator := context.allocator) -> (root: string, ok: bool) {
	if v, has := os.lookup_env("AGNT_HOME", context.temp_allocator); has && len(strings.trim_space(v)) > 0 {
		return strings.clone(strings.trim_right(v, "/"), allocator), true
	}
	home, has_home := os.lookup_env("HOME", context.temp_allocator)
	if !has_home || len(strings.trim_space(home)) == 0 {
		return "", false
	}
	return strings.concatenate({strings.trim_right(home, "/"), "/.agnt"}, allocator), true
}

// Diretório de configuração: `AGNT_CONFIG_DIR` > `$AGNT_HOME/config` > `$HOME/.agnt/config`.
resolve_config_dir :: proc(allocator := context.allocator) -> (dir: string, ok: bool) {
	if custom, has := os.lookup_env("AGNT_CONFIG_DIR", context.temp_allocator); has && len(strings.trim_space(custom)) > 0 {
		return strings.clone(strings.trim_right(custom, "/"), allocator), true
	}
	if root, has_root := resolve_state_root(context.temp_allocator); has_root {
		path, _ := filepath.join({root, "config"}, allocator)
		return path, true
	}
	return "", false
}
