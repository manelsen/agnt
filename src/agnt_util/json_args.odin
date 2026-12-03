package agnt_util

import "core:encoding/json"

// Leitura de argumentos JSON de tools com um dono único.
//
// `json.parse` devolve uma árvore que precisa de `destroy_value`. O `Args` é
// esse dono: as strings lidas por `args_string` são emprestadas e valem até
// `args_destroy`. Isso substitui o `json.unmarshal` sem liberação que vazava
// cada argumento de tool.
Args :: struct {
	root: json.Value,
	obj:  json.Object,
	ok:   bool,
}

args_parse :: proc(text: string, allocator := context.allocator) -> Args {
	root, err := json.parse(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if err != nil do return {}

	obj, is_obj := root.(json.Object)
	if !is_obj {
		json.destroy_value(root, allocator)
		return {}
	}
	return Args{root = root, obj = obj, ok = true}
}

args_destroy :: proc(a: ^Args, allocator := context.allocator) {
	if a.ok do json.destroy_value(a.root, allocator)
	a^ = {}
}

// As strings abaixo apontam para dentro de `a.root`; não libere o retorno.
args_string :: proc(a: ^Args, key: string) -> string {
	if v, has := a.obj[key]; has {
		if s, is_str := v.(json.String); is_str do return string(s)
	}
	return ""
}

args_int :: proc(a: ^Args, key: string, default := 0) -> int {
	if v, has := a.obj[key]; has {
		if n, is_int := v.(json.Integer); is_int do return int(n)
		if f, is_float := v.(json.Float); is_float do return int(f)
	}
	return default
}

args_bool :: proc(a: ^Args, key: string, default := false) -> bool {
	if v, has := a.obj[key]; has {
		if b, is_bool := v.(json.Boolean); is_bool do return bool(b)
	}
	return default
}
