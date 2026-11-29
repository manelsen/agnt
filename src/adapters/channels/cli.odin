package channels

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "../../agnt_util"

CLI_Channel :: struct {
    prompt: string,
    closed: bool,
    prompt_shown: bool,
}

cli_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    // Se o texto já foi impresso durante o streaming, não repete.
    if agnt_util.take_stream_displayed() {
        fmt.println()
        return true
    }
    fmt.printf("\n[Assistant]: %s\n\n", msg.content)
    return true
}

cli_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^CLI_Channel)self
    if s.closed do return {}, false

    if !s.prompt_shown {
        fmt.print(s.prompt)
        s.prompt_shown = true
    }

    line, ok := agnt_util.read_line()
    s.prompt_shown = false
    if !ok {
        // Fim do stdin (ex: entrada via pipe): encerra o loop em vez de girar para sempre
        s.closed = true
        fmt.println()
        return {}, false
    }

    input := strings.trim_space(line)
    if len(input) == 0 {
        return {}, false
    }

    msg := agnt_types.Message {
        role = .User,
        content = strings.clone(input),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }

    return msg, true
}

cli_is_closed :: proc(self: rawptr) -> bool {
    s := cast(^CLI_Channel)self
    return s.closed
}

make_cli_channel :: proc(prompt: string = "> ") -> agnt_ports.Channel {
    data := new(CLI_Channel)
    data.prompt = prompt
    return agnt_ports.Channel {
        data = data,
        send = cli_send,
        poll = cli_poll,
        is_closed = cli_is_closed,
    }
}
