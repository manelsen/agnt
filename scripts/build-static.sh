#!/usr/bin/env bash
# Gera um ELF estático com musl, mbedTLS e SQLite vendorizados.
# Saída: build/agnt-static (não sobrescreve o binário em uso).
set -euo pipefail

cd "$(dirname "$0")/.."
command -v musl-gcc >/dev/null || { echo "musl-gcc não encontrado (instale musl-tools)" >&2; exit 1; }

# O Odin precisa que os caminhos de foreign import existam durante o build
# do objeto. Os arquivos glibc não entram no ELF final; o link usa os -musl.
if [ ! -f build/libagnt_tls.a ] || [ ! -f build/libsqlite3.a ]; then
    ./scripts/build-deps.sh glibc
fi
./scripts/build-deps.sh musl

rm -f build/agnt-static-*.o
odin build src -build-mode:object -out:build/agnt-static

musl-gcc -static -O2 -no-pie -Wl,--gc-sections \
    -o build/agnt-static \
    build/agnt-static-*.o \
    build/libagnt_tls-musl.a \
    build/libsqlite3-musl.a \
    -lm -lpthread

if command -v strip >/dev/null; then
    strip build/agnt-static
fi

file build/agnt-static
ls -lh build/agnt-static
