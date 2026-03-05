package channels

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

CLI_Channel :: struct {
    prompt: string,
}

cli_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    fmt.printf("\n[Assistant]: %s\n\n", msg.content)
    return true
}

cli_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^CLI_Channel)self
    
    // Se o stdin não for um terminal, precisamos de cuidado para não floodar
    fmt.print(s.prompt)

    buf: [1024]byte
    n, err := os.read(os.stdin, buf[:])
    if err != nil || n <= 0 {
        // Se houve erro ou EOF, espera um pouco para não floodar o CPU
        time.sleep(1000 * time.Millisecond)
        return {}, false
    }

    input := strings.trim_space(string(buf[:n]))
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

make_cli_channel :: proc(prompt: string = "> ") -> agnt_ports.Channel {
    data := new(CLI_Channel)
    data.prompt = prompt
    return agnt_ports.Channel {
        data = data,
        send = cli_send,
        poll = cli_poll,
    }
}
