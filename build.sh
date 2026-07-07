#!/usr/bin/env bash
# Reconstructable build+flash pipeline for milktea-on-ESP32 (see learnings.md).
# Usage: ./build.sh [TARGET] [flash]      TARGET = c3 | c5   (default c5)
set -euo pipefail
cd "$(dirname "$0")"

TARGET=c5
FLASH=no
for a in "$@"; do
  case "$a" in
    c3|c5) TARGET="$a" ;;
    flash) FLASH=yes ;;
  esac
done

case "$TARGET" in
  c3)
    FQBN=esp32:esp32:esp32c3
    LDSCRIPT=got_plt_fix_c3.ld
    BUILDDIR=build_out_c3
    PORT=${PORT:-/dev/cu.usbmodem114301}
    ;;
  c5)
    FQBN=esp32:esp32:esp32c5
    LDSCRIPT=got_plt_fix_c5.ld
    BUILDDIR=build_out_c5
    PORT=${PORT:-/dev/cu.usbserial-11430}
    ;;
esac

C3C=~/cousas/c3c/build/c3c
AR=$( { find ~/.arduino15 ~/Library/Arduino15 -name 'riscv32-esp-elf-ar' 2>/dev/null || true; } | head -1)
READELF=$( { find ~/.arduino15 ~/Library/Arduino15 -name 'riscv32-esp-elf-readelf' 2>/dev/null || true; } | head -1)
OBJ=obj/elf-riscv32_new

echo "== target=$TARGET fqbn=$FQBN ld=$LDSCRIPT port=$PORT =="

echo "== 1. compile C3 =="
rm -rf "$OBJ"; mkdir -p "$OBJ"
"$C3C" compile-only \
  --target elf-riscv32 --riscv-abi=int-only --riscv-cpu=rvimac --reloc=none \
  --memory-env=small -O2 --safe=yes \
  --obj-out "$OBJ" \
  src/counter.c3 src/milktea/*.c3 src/xray/*.c3 src/glaze/*.c3

echo "== 2. archive (minus libc.o) =="
cd "$OBJ"
FIRST=std.core.mem.allocators.o
FILES=("$FIRST")
for f in *.o; do
  case "$f" in
    "$FIRST"|libc.o) ;;
    *) FILES+=("$f") ;;
  esac
done
"$AR" rcs libmilktea.a "${FILES[@]}"
cd - >/dev/null
cp "$OBJ/libmilktea.a" sketch/src/milktea_c3/libmilktea.a

echo "== 3. arduino-cli compile =="
arduino-cli compile --fqbn "$FQBN" sketch \
  --build-path "$BUILDDIR" \
  --build-property "compiler.c.elf.extra_flags=-Wl,-T,$(pwd)/sketch/$LDSCRIPT" \
  --build-property "compiler.libraries.ldflags=-Wl,--whole-archive $(pwd)/sketch/src/milktea_c3/libmilktea.a -Wl,--no-whole-archive"

echo "== 3b. verify .got/.got.plt placement =="
ELF=$(ls "$BUILDDIR"/*.elf 2>/dev/null | head -1)
if [ -n "${ELF:-}" ] && [ -n "${READELF:-}" ]; then
  "$READELF" -S "$ELF" | grep -E '\.got(\.plt)?\b' || echo "  (no .got sections found — check DISCARD!)"
fi

if [ "$FLASH" = yes ]; then
  echo "== 4. flash =="
  arduino-cli upload --fqbn "$FQBN" -p "$PORT" --input-dir "$BUILDDIR" sketch
fi
