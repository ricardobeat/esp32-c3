#!/usr/bin/env bash
# Reconstructable build+flash pipeline for milktea-on-ESP32 (see learnings.md).
set -euo pipefail
cd "$(dirname "$0")"

C3C=~/cousas/c3c/build/c3c
AR=$( { find ~/.arduino15 ~/Library/Arduino15 -name 'riscv32-esp-elf-ar' 2>/dev/null || true; } | head -1)
PORT=${PORT:-/dev/cu.usbmodem114301}
OBJ=obj/elf-riscv32_new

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
arduino-cli compile --fqbn esp32:esp32:esp32c3 sketch \
  --build-path build_out_c3 \
  --build-property "compiler.c.elf.extra_flags=-Wl,-T,$(pwd)/sketch/got_plt_fix_c3.ld" \
  --build-property "compiler.libraries.ldflags=-Wl,--whole-archive $(pwd)/sketch/src/milktea_c3/libmilktea.a -Wl,--no-whole-archive"

if [ "${1:-}" = "flash" ]; then
  echo "== 4. flash =="
  arduino-cli upload --fqbn esp32:esp32:esp32c3 -p "$PORT" --input-dir build_out_c3 sketch
fi
