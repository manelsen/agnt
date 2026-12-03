package agnt_core

import "core:c"

// Bindings minimalistas para o SQLite vendorizado
foreign import sqlite3 "../../build/libsqlite3.a"

// Tipos básicos do SQLite
sqlite3_ptr :: rawptr
sqlite3_stmt_ptr :: rawptr

OK      :: 0
ROW     :: 100
DONE    :: 101

@(default_calling_convention="c")
foreign sqlite3 {
    sqlite3_open          :: proc(filename: cstring, ppDb: ^sqlite3_ptr) -> c.int ---
    sqlite3_close         :: proc(db: sqlite3_ptr) -> c.int ---
    sqlite3_exec          :: proc(db: sqlite3_ptr, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
    sqlite3_prepare_v2    :: proc(db: sqlite3_ptr, sql: cstring, nByte: c.int, ppStmt: ^sqlite3_stmt_ptr, pTail: ^cstring) -> c.int ---
    sqlite3_step          :: proc(stmt: sqlite3_stmt_ptr) -> c.int ---
    sqlite3_column_text   :: proc(stmt: sqlite3_stmt_ptr, iCol: c.int) -> cstring ---
    sqlite3_column_int64  :: proc(stmt: sqlite3_stmt_ptr, iCol: c.int) -> c.int64_t ---
    sqlite3_bind_text     :: proc(stmt: sqlite3_stmt_ptr, iCol: c.int, zData: cstring, nData: c.int, xDel: rawptr) -> c.int ---
    sqlite3_bind_int64    :: proc(stmt: sqlite3_stmt_ptr, iCol: c.int, value: c.int64_t) -> c.int ---
    sqlite3_finalize      :: proc(stmt: sqlite3_stmt_ptr) -> c.int ---
    sqlite3_errmsg        :: proc(db: sqlite3_ptr) -> cstring ---
    sqlite3_free          :: proc(p: cstring) ---
    // Espera (em ms) antes de devolver SQLITE_BUSY: sem isso, dois processos
    // no mesmo workspace fazem o segundo perder o banco.
    sqlite3_busy_timeout  :: proc(db: sqlite3_ptr, ms: c.int) -> c.int ---
}
