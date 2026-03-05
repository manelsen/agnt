package agnt_ports

import "../agnt_types"

Tool_Result :: struct {
    success: bool,
    output:  string,
    error:   string,
}

Tool :: struct {
    data:            rawptr,
    name:            string,
    description:     string,
    parameters_json: string, // JSON Schema
    execute:         proc(self: rawptr, args_json: string) -> Tool_Result,
}
