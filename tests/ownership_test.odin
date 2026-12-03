package tests

import "core:mem"
import "core:strings"
import "core:testing"

import agnt_core "../src/agnt_core"
import agnt_ports "../src/agnt_ports"
import agnt_util "../src/agnt_util"

@(test)
test_strings_slice_destroy :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	items := make([]string, 2, alloc)
	items[0] = strings.clone("primeiro", alloc)
	items[1] = strings.clone("segundo", alloc)
	agnt_util.strings_slice_destroy(items, alloc)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_tool_result_destroy :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	result := agnt_ports.Tool_Result {
		success = true,
		output  = strings.clone("saída"),
	}
	agnt_ports.tool_result_destroy(&result)

	testing.expect_value(t, result.output, "")
	testing.expect_value(t, result.error, "")
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_args_parse_extrai_e_libera :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	{
		args := agnt_util.args_parse(`{"query":"identidade","n":3,"dry_run":true}`, alloc)
		defer agnt_util.args_destroy(&args, alloc)

		testing.expect(t, args.ok, "objeto válido deveria parsear")
		testing.expect_value(t, agnt_util.args_string(&args, "query"), "identidade")
		testing.expect_value(t, agnt_util.args_int(&args, "n"), 3)
		testing.expect_value(t, agnt_util.args_bool(&args, "dry_run"), true)
		testing.expect_value(t, agnt_util.args_string(&args, "ausente"), "")
		testing.expect_value(t, agnt_util.args_int(&args, "ausente", 7), 7)
	}

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_args_parse_rejeita_json_invalido :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	{
		args := agnt_util.args_parse("{", alloc)
		defer agnt_util.args_destroy(&args, alloc)
		testing.expect(t, !args.ok)
	}

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_args_parse_rejeita_nao_objeto :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	{
		args := agnt_util.args_parse(`[1,2,3]`, alloc)
		defer agnt_util.args_destroy(&args, alloc)
		testing.expect(t, !args.ok)
	}

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_memory_entries_destroy :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	entries := agnt_core.Memory_Entries{}
	entries.items = make([dynamic]agnt_core.Memory_Entry, 0, alloc)
	append(&entries.items, agnt_core.Memory_Entry {
		key     = strings.clone("linguagem", alloc),
		content = strings.clone("Odin", alloc),
	})
	append(&entries.items, agnt_core.Memory_Entry {
		key     = strings.clone("runtime", alloc),
		content = strings.clone("bwrap", alloc),
	})
	agnt_core.memory_entries_destroy(&entries, alloc)

	testing.expect_value(t, len(entries.items), 0)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_relations_destroy :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	rels := agnt_core.Relation_List{}
	rels.items = make([dynamic]string, 0, alloc)
	append(&rels.items, strings.clone("(A) --[criou]--> (B)", alloc))
	append(&rels.items, strings.clone("(B) --[usa]--> (C)", alloc))
	agnt_core.relations_destroy(&rels, alloc)

	testing.expect_value(t, len(rels.items), 0)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_memory_db_nil_guardas :: proc(t: ^testing.T) {
	testing.expect(t, !agnt_core.memory_db_store(nil, "k", "v", "c"))
	testing.expect(t, !agnt_core.memory_db_connect(nil, "a", "b", "c"))

	empty_db: agnt_core.Memory_DB
	testing.expect(t, !agnt_core.memory_db_store(&empty_db, "k", "v", "c"))
	testing.expect(t, !agnt_core.memory_db_connect(&empty_db, "a", "b", "c"))

	entries := agnt_core.memory_db_recall(nil, "qualquer")
	defer agnt_core.memory_entries_destroy(&entries)
	testing.expect_value(t, len(entries.items), 0)

	relations := agnt_core.memory_db_trace(&empty_db, "qualquer")
	defer agnt_core.relations_destroy(&relations)
	testing.expect_value(t, len(relations.items), 0)

	dump := agnt_core.memory_db_dump(nil)
	defer delete(dump)
	testing.expect(t, len(dump) > 0, "dump sem banco deve ser string alocada")
}

@(test)
test_memory_db_dump_usa_alocador :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	dump := agnt_core.memory_db_dump(nil, alloc)
	testing.expect(t, len(dump) > 0)
	delete(dump, alloc)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}
