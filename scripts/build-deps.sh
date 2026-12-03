#!/usr/bin/env bash
# Compila as dependências C vendorizadas (mbedTLS + SQLite + ponte TLS).
#
#   ./scripts/build-deps.sh          # glibc, para desenvolvimento/testes
#   ./scripts/build-deps.sh musl     # musl, para o binário estático
#
# Gera build/libsqlite3.a, build/libagnt_tls.a (glibc) ou as variantes -musl.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
MODE=${1:-glibc}

case "$MODE" in
glibc)
    CC=${CC:-cc}
    SUFFIX=""
    BUILD_DIR="build/mbedtls"
    PIC="-fPIC"
    CMAKE_PIC="ON"
    ;;
musl)
    CC=${CC:-musl-gcc}
    command -v "$CC" >/dev/null || { echo "musl-gcc não encontrado (instale musl-tools)" >&2; exit 1; }
    SUFFIX="-musl"
    BUILD_DIR="build/mbedtls-musl"
    PIC=""
    CMAKE_PIC="OFF"
    ;;
*)
    echo "uso: $0 [glibc|musl]" >&2
    exit 2
    ;;
esac

command -v cmake >/dev/null || { echo "cmake não encontrado" >&2; exit 1; }
command -v ar >/dev/null || { echo "ar não encontrado" >&2; exit 1; }
mkdir -p build

echo "[deps] mbedTLS 3.x ($MODE)"
cmake -S vendor/mbedtls -B "$BUILD_DIR" \
    -DENABLE_TESTING=OFF \
    -DENABLE_PROGRAMS=OFF \
    -DUSE_SHARED_MBEDTLS_LIBRARY=OFF \
    -DUSE_STATIC_MBEDTLS_LIBRARY=ON \
    -DCMAKE_POSITION_INDEPENDENT_CODE="$CMAKE_PIC" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$CC" >/dev/null
cmake --build "$BUILD_DIR" -j"$(nproc)" >/dev/null

echo "[deps] SQLite amalgamation ($MODE)"
# shellcheck disable=SC2086
"$CC" -O2 $PIC -I vendor/sqlite3 -c vendor/sqlite3/sqlite3.c \
    -o "build/sqlite3${SUFFIX}.o" \
    -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DQS=0
ar rcs "build/libsqlite3${SUFFIX}.a" "build/sqlite3${SUFFIX}.o"

echo "[deps] ponte TLS ($MODE)"
# shellcheck disable=SC2086
"$CC" -O2 $PIC -I vendor/mbedtls/include -c vendor/tls/tls_mbedtls.c \
    -o "build/tls_mbedtls${SUFFIX}.o"

cat > "build/libagnt_tls${SUFFIX}.mri" <<MRI
create build/libagnt_tls${SUFFIX}.a
addmod build/tls_mbedtls${SUFFIX}.o
addlib ${BUILD_DIR}/library/libmbedtls.a
addlib ${BUILD_DIR}/library/libmbedx509.a
addlib ${BUILD_DIR}/library/libmbedcrypto.a
addlib ${BUILD_DIR}/3rdparty/everest/libeverest.a
addlib ${BUILD_DIR}/3rdparty/p256-m/libp256m.a
save
end
MRI
ar -M < "build/libagnt_tls${SUFFIX}.mri"

echo "[deps] ok: build/libagnt_tls${SUFFIX}.a, build/libsqlite3${SUFFIX}.a"
