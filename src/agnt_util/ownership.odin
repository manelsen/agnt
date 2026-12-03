package agnt_util

// Libera cada string de uma lista e depois o backing array.
//
// `delete` em `[]string` libera apenas o array. Use este helper para argv,
// listas de relações e qualquer slice de strings cujos elementos pertencem ao
// chamador.
strings_slice_destroy :: proc(items: []string, allocator := context.allocator) {
	for s in items {
		if len(s) > 0 do delete(s, allocator)
	}
	delete(items, allocator)
}
