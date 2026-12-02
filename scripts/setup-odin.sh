#!/usr/bin/env bash
# Instala uma toolchain Odin funcional a partir do PyPI, sem apt e sem release
# do GitHub (os dois estão bloqueados neste ambiente).
#
# O que este script NÃO faz: gerar uma toolchain distribuível. Ele é uma
# montagem para rodar `odin build` / `odin test` aqui. Só x86-64: a libLLVM do
# PyPI compila apenas esse alvo.
#
# Uso:  ./scripts/setup-odin.sh [PREFIXO]
#       PREFIXO padrão: ~/.local/odin-toolchain
# Depois: export ODIN_ROOT=$PREFIXO/odin PATH=$PREFIXO/bin:$PREFIXO/odin:$PATH
#
# Ver docs/toolchain-odin.md para a explicação de cada peça.
set -euo pipefail

PREFIX="${1:-$HOME/.local/odin-toolchain}"
LLVM_VERSION="22.1.8"   # tem que casar com os headers llvm-c/ vendorizados na tag
# A tag tem que casar com o que o README pede. Ficou em dev-2026-11 enquanto o
# README já exigia dev-2026-12, e o resultado era o pior tipo de erro: o script
# instalava uma toolchain que NÃO compila o próprio repositório, e a falha
# aparecia depois, num `base64.decode` com assinatura diferente.
ODIN_TAG="dev-2026-12"

mkdir -p "$PREFIX"/{bin,odin,src,inc/llvm/Config,build}
cd "$PREFIX/src"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- 1. libLLVM
if [ ! -f "$PREFIX/src/libLLVM.so.22.1" ]; then
  say "Baixando libLLVM $LLVM_VERSION (wheel karellen-llvm-core do PyPI)"
  python3 -m pip download --no-deps --only-binary=:all: \
    --platform manylinux_2_28_x86_64 --python-version 3.11 --implementation cp \
    -d "$PREFIX/src" "karellen-llvm-core==$LLVM_VERSION" >/dev/null
  unzip -o -q "$PREFIX/src"/karellen_llvm_core-*.whl -d "$PREFIX/src/core"
  cp "$PREFIX/src/core"/karellen_llvm_core-*.data/data/lib/libLLVM.so.22.1 "$PREFIX/src/"
  # libc++ vem no mesmo wheel: a libLLVM do conda é linkada contra ela
  XL="$(echo "$PREFIX/src/core"/karellen_llvm_core-*.data/data/lib/x86_64-unknown-linux-gnu)"
  for f in libc++.so.1 libc++abi.so.1 libunwind.so.1; do
    ln -sf "$XL/${f}.0" "$XL/$f" 2>/dev/null || true
  done
  echo "$XL" > "$PREFIX/src/xl.path"
fi
XL="$(cat "$PREFIX/src/xl.path")"

# ------------------------------------------------------------------- 2. zig
if [ ! -x "$PREFIX/src/zig-dir/zig" ]; then
  say "Baixando zig (serve de clang para o backend do Odin)"
  python3 -m pip download --no-deps --only-binary=:all: \
    --platform manylinux2010_x86_64 --python-version 3.11 --implementation py \
    -d "$PREFIX/src" ziglang >/dev/null
  unzip -o -q "$PREFIX/src"/ziglang-*.whl -d "$PREFIX/src/zigpack"
  # o zig procura lib/ ao lado do executável: tem que ficar na árvore extraída
  mv "$PREFIX/src/zigpack/ziglang" "$PREFIX/src/zig-dir"
  PREFIX_ZIG="$PREFIX/src/zig-dir/zig"
  chmod +x "$PREFIX_ZIG"
fi

# ------------------------------------------------------------------ 3. fonte
if [ ! -d "$PREFIX/src/odin-src" ]; then
  say "Baixando o fonte do Odin ($ODIN_TAG)"
  curl -fsSL "https://codeload.github.com/odin-lang/Odin/tar.gz/refs/tags/$ODIN_TAG" \
    -o "$PREFIX/src/odin.tar.gz"
  mkdir -p "$PREFIX/src/odin-src"
  tar xzf "$PREFIX/src/odin.tar.gz" -C "$PREFIX/src/odin-src" --strip-components=1
fi

# ------------------------------------------------------- 4. llvm-config.h
# Os headers llvm-c/ vêm vendorizados com o Odin; só falta este, que
# normalmente o llvm-config gera.
cat > "$PREFIX/inc/llvm/Config/llvm-config.h" <<'EOF'
#ifndef LLVM_CONFIG_H
#define LLVM_CONFIG_H
#define LLVM_VERSION_MAJOR 22
#define LLVM_VERSION_MINOR 1
#define LLVM_VERSION_PATCH 8
#define LLVM_VERSION_STRING "22.1.8"
#define LLVM_DEFAULT_TARGET_TRIPLE "x86_64-unknown-linux-gnu"
#define LLVM_HOST_TRIPLE "x86_64-unknown-linux-gnu"
#define LLVM_ENABLE_THREADS 1
#define LLVM_HAS_ATOMICS 1
#define LLVM_USE_SANITIZER ""
#define LLVM_ENABLE_DUMP
#define LLVM_ENABLE_UNWIND_TABLES 1
#define LLVM_ENABLE_ABI_BREAKING_CHECKS 0
#define LLVM_ENABLE_ASSERTIONS 0
#define LLVM_ENABLE_EH 0
#define LLVM_ENABLE_RTTI 0
#define LLVM_USE_INTEL_JITEVENTS 0
#define LLVM_USE_OPROFILE 0
#define LLVM_USE_PERF 0
#endif
EOF

# --------------------------------------------------- 5. stubs dos alvos
# A libLLVM do conda-forge só compila X86. O Odin referencia os outros quatro
# em tempo de link. Só TargetInfo aborta (é chamada na inicialização do alvo).
cat > "$PREFIX/src/stubs.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#define ALVO(n) \
  void LLVMInitialize##n##TargetInfo(void){fprintf(stderr,"odin: alvo " #n " nao existe nesta libLLVM (build so-x86)\n");abort();} \
  void LLVMInitialize##n##Target(void){} void LLVMInitialize##n##TargetMC(void){} \
  void LLVMInitialize##n##AsmPrinter(void){} void LLVMInitialize##n##AsmParser(void){} \
  void LLVMInitialize##n##Disassembler(void){}
ALVO(AArch64) ALVO(ARM) ALVO(RISCV) ALVO(WebAssembly)
EOF

# ------------------------------------------------------- 6. compilar Odin
if [ ! -x "$PREFIX/odin/odin" ]; then
  say "Compilando o compilador Odin (leva ~1 min)"
  cd "$PREFIX/src/odin-src"
  # -Dgb_inline=inline: o gb.h marca uma função varargs como always_inline e o GCC recusa
  g++ -std=c++14 -O1 -c -Dgb_inline=inline -I src -I "$PREFIX/inc" \
      -DODIN_VERSION_RAW="\"$ODIN_TAG\"" src/main.cpp -o "$PREFIX/build/main.o"
  g++ -std=c++14 -c -O1 -w src/libtommath.cpp -o "$PREFIX/build/tommath.o"
  gcc -c -O2 -fPIC "$PREFIX/src/stubs.c" -o "$PREFIX/build/stubs.o"
  g++ -pthread -o "$PREFIX/odin/odin.bin" \
      "$PREFIX/build/main.o" "$PREFIX/build/tommath.o" "$PREFIX/build/stubs.o" \
      -L"$PREFIX/src" -l:libLLVM.so.22.1 \
      -L"$XL" -l:libc++.so.1 -l:libc++abi.so.1 -l:libunwind.so.1 \
      -Wl,-rpath,"$PREFIX/src" -Wl,-rpath,"$XL" -ldl

  cp -r base core vendor "$PREFIX/odin/"
fi

# ------------------------------------------------- 7. wrapper do próprio odin
# libLLVM é NEEDED de libc++.so.1 e o RUNPATH do executável não se propaga
# para as dependências. O wrapper resolve isso sem depender do chamador.
mv "$PREFIX/odin/odin" "$PREFIX/odin/odin.bin" 2>/dev/null || true
cat > "$PREFIX/odin/odin" <<EOF
#!/bin/sh
LD_LIBRARY_PATH="$PREFIX/src:$XL\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" \
  exec "$PREFIX/odin/odin.bin" "\$@"
EOF
chmod +x "$PREFIX/odin/odin"

# ------------------------------------------------------ 8. clang wrapper
cat > "$PREFIX/bin/clang" <<EOF
#!/bin/sh
exec "$PREFIX/src/zig-dir/zig" cc "\$@"
EOF
cat > "$PREFIX/bin/clang++" <<EOF
#!/bin/sh
exec "$PREFIX/src/zig-dir/zig" c++ "\$@"
EOF
cat > "$PREFIX/bin/ar" <<EOF
#!/bin/sh
exec "$PREFIX/src/zig-dir/zig" ar "\$@"
EOF
chmod +x "$PREFIX/bin/clang" "$PREFIX/bin/clang++" "$PREFIX/bin/ar"

# ------------------------------------------------ 9. libsqlite3.so (link)
if [ ! -e /usr/lib/x86_64-linux-gnu/libsqlite3.so ] && [ -e /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 ]; then
  say "Criando symlink libsqlite3.so (o sistema só tem .so.0)"
  sudo ln -sf /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 /usr/lib/x86_64-linux-gnu/libsqlite3.so || \
    echo "   aviso: sem sudo; crie o symlink à mão se o link falhar"
fi

say "Pronto."
echo
echo "Use assim:"
echo "  export ODIN_ROOT=$PREFIX/odin"
echo "  export PATH=$PREFIX/bin:\$ODIN_ROOT:\$PATH"
echo "  odin version && odin build src -o:speed -out:agnt"
