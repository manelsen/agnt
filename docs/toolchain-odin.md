# Toolchain Odin, montada do zero neste sandbox

Não havia `odin`, e os caminhos óbvios estavam bloqueados. Isto é o que
funcionou, para não ser redescoberto. **Tudo abaixo foi executado.**

## O bloqueio

| caminho | resultado |
|---|---|
| release do GitHub (`odin-linux-amd64-*.tar.gz`) | 302 para `release-assets.githubusercontent.com`, que fecha a conexão no handshake TLS |
| fonte (`codeload.github.com`, tag `dev-2026-11`) | funciona, 159 MB, **mas não tem compilador pronto** |
| `apt-get install llvm-dev` | `deb.debian.org` inacessível (TCP connect falha) |
| `libclang` do PyPI | tem só a API C (*parsing*); 3 símbolos `LLVM*`, nenhum codegen |
| `repodata` do conda-forge | SSL quebrado |
| npm | nenhum pacote com o compilador |

## O caminho que funcionou

**1. Headers e binutils: wheels `karellen-llvm-*` do PyPI.**

```
pip download --only-binary=:all: --platform manylinux_2_28_x86_64 \
  karellen-llvm-core==22.1.8          # libLLVM.so.22.1 (84 MB)
```

Esses wheels **não** trazem headers LLVM, só `.so` + binutils (`llvm-ar`,
`llvm-objdump`, ...). O Odin vendoriza os headers C (`src/llvm-c/`), então só
falta `llvm/Config/llvm-config.h`, que foi escrito à mão em
`/tmp/odin-inc/llvm/Config/llvm-config.h`. A versão tem que casar com os
headers vendorizados: **a tag pede LLVM 22** — com 17, o build para em
`LLVMX86_MMXTypeKind` e `LLVMDIBuilderInsertDeclareAtEnd` (API mudou).

**2. Compilar o Odin (4 min).**

```
g++ -std=c++14 -O1 -c -Dgb_inline=inline -I src -I /tmp/odin-inc \
    -DODIN_VERSION_RAW='"dev-2026-11"' src/main.cpp -o main.o
```

`-Dgb_inline=inline` é obrigatório: o gb.h marca `gb_fprintf_va` (varargs) como
`always_inline`, e o GCC recusa.

**3. Linkar contra a libLLVM.** Ela usa `libc++`, não `libstdc++` — o pacote
traz `libc++.so.1`, `libc++abi.so.1`, `libunwind.so.1` em
`x86_64-unknown-linux-gnu/`. Precisa de symlinks sem versão.

**4. Os 28 símbolos que faltam.** A `libLLVM` do PyPI só compila o alvo
**X86** (o conda-forge exclui o resto). O linker pede AArch64, ARM, RISCV e
WebAssembly. Stubs em C resolvem; só `LLVMInitialize<Target>TargetInfo` aborta,
o resto é no-op. Isso limita a toolchain a **x86-64**, que é o alvo do `agnt`.

**5. `clang` para o backend.** O Odin chama `clang` como subprocesso. Sem
toolchain do sistema, o wheel `ziglang` resolve: `zig cc` é clang 22 com
`libc` embutida. Wrappers em `/opt/llvm/bin/{clang,clang++,ar}` chamando
`zig cc`/`zig c++`/`zig ar`.

**6. `libsqlite3.so`.** O sistema tem só `.so.0`; o Odin pede `libsqlite3.so`.
Um symlink resolve.

## Resultado

```
$ odin version
dev-2026-11

$ odin build src -o:speed -out:agnt
19 s → agnt de 1,4 MiB

$ odin test tests
97 testes, todos passando, 2,1 s

$ ldd agnt
libsqlite3.so.0, libc.so.6, libm.so.6     ← libssl NÃO aparece (dlopen)
```

## Limitações, ditas

- **Só x86-64.** Cross-compile para ARM/AArch64/RISCV/wasm não funciona: falta
  o codegen desses alvos na `libLLVM`. Compilar *para* eles exigiria LLVM do
  sistema.
- **É uma montagem, não uma instalação.** Nada em `/opt/odin` é reprodutível a
  partir de um comando; o `llvm-config.h` é escrito à mão e os stubs são meus.
  Serve para **rodar os testes e provar comportamento**, não para distribuir.
- **A versão do LLVM (22.1.8) não é a de release** (a tag sugere 22, e é o que
  temos).

## Receita curta

```sh
pip download --only-binary=:all: --platform manylinux_2_28_x86_64 \
  -d /tmp/lw22 karellen-llvm-core==22.1.8
pip download --only-binary=:all: --platform manylinux2010_x86_64 -d /tmp/zg ziglang
# untar; escrever llvm/Config/llvm-config.h (versão 22); compilar main.cpp;
# linkar com -l:libLLVM.so.22.1 -l:libc++.so.1; stubs para os 4 alvos ausentes;
# wrappers clang→zig cc; ln -s libsqlite3.so.0 libsqlite3.so
```
