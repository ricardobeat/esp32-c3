# Running milktea (C3 TUI framework) natively on bare-metal ESP32 — learnings

This documents the process of getting [milktea](https://github.com/) (a Bubbletea-style
TUI framework written in [C3](https://c3-lang.org)), along with its `xray` diffing
renderer and `glaze` styling library, running **natively on an ESP32**, with no host
machine involved — compiled straight to RISC-V machine code via `c3c`, linked into an
Arduino/ESP-IDF firmware image, and executed directly on the chip.

Enough detail is captured here to reconstruct the whole thing, and to write it up
properly later.

## Why

The original project (`doorbell`) is a small ESP32-based project targeting a Cheap
Yellow Display board (ESP32-2432S028R, ILI9341 SPI TFT via LovyanGFX). Along the way, a
side quest formed: milktea/xray/glaze are genuinely nice TUI libraries written in C3, a
small systems language with an LLVM backend, C ABI compatibility, and no GC. Since `c3c`
can already target bare-metal RISC-V (`elf-riscv32`), the question became: instead of
building a one-off Cell-diffing renderer and driving it from a laptop over serial, could
the actual, unmodified-API milktea framework just run *on the ESP32 itself*, with app
code written exactly like any other milktea program? That turned out to be possible, but
required chasing down bugs at basically every layer of the stack: c3c's LLVM codegen,
the ESP-IDF/Arduino linker scripts, our own TLS bootstrap, and C3's own standard library
assumptions about what a "thread" is.

## Boards used

- **Target**: Cheap Yellow Display (ESP32-2432S028R) — the eventual home for this, an
  Xtensa-class board initially assumed, but actually the *display* board is an ESP32-C5
  (RISC-V) variant in this project's revision.
- **Debug board**: a bare ESP32-C3 dev board (no display, no peripherals), added
  specifically because the CYD's exposed connector doesn't route the C5's native
  USB-JTAG pins. The C3 has native USB-JTAG exposed directly on its USB port, so it
  became the primary debugging target for the toolchain-level bugs (all of which were
  chip-family-agnostic RISC-V/linker/compiler issues, reproducible on either board).

## Architecture

```
counter.c3 (unmodified milktea app)
   └─ imports milktea, glaze
        └─ milktea/xray (vendored copies, patched only where POSIX symbols collide)
             └─ tty.c3 (patched: esp32_-prefixed externs instead of raw POSIX names)
                  └─ shim.c (C shim: FreeRTOS mutex/cond/task backend, TLS bootstrap,
                             synthetic stdin/stdout ring buffers, panic printer)
                       └─ sketch.ino (Arduino entry point: xTaskCreate → C3 main())
```

Everything under `src/milktea`, `src/xray`, `src/glaze` is a vendored copy of the real
libraries (test/snapshot files stripped) with a handful of ESP32-specific patch files
added alongside (not modifying the original files where avoidable — `esp_alloc.c3`,
`esp_panic.c3`, `esp_sync.c3` are net-new files that *reopen* existing C3 modules to
inject platform-specific behavior; see "module reopening" below).

## The build pipeline (reconstructable end to end)

1. **Compile C3 sources with the patched `c3c`** (see "The `tp` register bug" below for
   why it's patched):
   ```bash
   ~/cousas/c3c/build/c3c compile-only \
     --target elf-riscv32 --riscv-abi=int-only --riscv-cpu=rvimac --reloc=none \
     --memory-env=small -O2 --safe=yes \
     --obj-out obj/elf-riscv32_new \
     src/counter.c3 src/milktea/*.c3 src/xray/*.c3 src/glaze/*.c3
   ```
   This produces one `.o` per C3 module (both our own code and whichever stdlib modules
   got pulled in transitively — dstring, string formatting, math, the nolibc allocator
   variants, etc).

2. **Package into a static archive, deliberately excluding `libc.o`**:
   ```bash
   AR=.../riscv32-esp-elf-ar
   cd obj/elf-riscv32_new
   FIRST=std.core.mem.allocators.o   # must init before anything else touches the allocator
   FILES=("$FIRST")
   for f in *.o; do
     case "$f" in
       "$FIRST"|libc.o) ;;   # libc.o's weak fopen/puts/malloc stubs conflict with ESP-IDF's own
       *) FILES+=("$f") ;;
     esac
   done
   $AR rcs libmilktea.a "${FILES[@]}"
   ```

3. **Compile the Arduino sketch, force-including the whole archive and splicing in a
   custom linker script**:
   ```bash
   arduino-cli compile --fqbn esp32:esp32:esp32c3 sketch \
     --build-path build_out_c3 \
     --build-property "compiler.c.elf.extra_flags=-Wl,-T,$(pwd)/sketch/got_plt_fix_c3.ld" \
     --build-property "compiler.libraries.ldflags=-Wl,--whole-archive $(pwd)/sketch/src/milktea_c3/libmilktea.a -Wl,--no-whole-archive"
   ```

4. **Flash and read serial** (native USB-CDC on the C3 needs an explicit DTR/RTS toggle
   to trigger the bootloader's auto-reset — plain `cat`/`arduino-cli monitor` sometimes
   silently miss the boot banner because they don't do this toggle before the OS finishes
   opening the port):
   ```python
   import serial, time
   s = serial.Serial('/dev/cu.usbmodem114301', 115200, timeout=1)
   s.setDTR(False); s.setRTS(True); time.sleep(0.1); s.setRTS(False); time.sleep(0.5)
   # then just read()
   ```

Six interlocking, load-bearing pieces make this work, none of which is optional:
patched `c3c` (`+reserve-x4`), the whole-archive-minus-`libc.o` packaging rule, the
`got_plt_fix_c3.ld` linker script, the C-side TLS bootstrap, per-task TLS blocks, and
correct stack/heap sizing. Losing any one of them regresses to a silent crash.

## Bug log, in the order they were found

Each of these was a genuinely separate root cause — the crash signature at each step
looked similar (a fault, or silence) but the underlying bug was different every time.
This is the part most worth writing up: *how many distinct layers of "obviously this
should just work" turned out not to*.

### 1. `.got`/`.got.plt` discarded by ESP-IDF's own linker script

**Symptom**: link-time or (if it slips through) a runtime crash at a GOT-relative load.

**Root cause**: ESP-IDF's `sections.ld` unconditionally puts `.got`/`.got.plt` in a
`/DISCARD/` block. This is a real ESP-IDF gap (tracked upstream as "GCC-382") — it
assumes GCC-only static builds never emit GOT-relative relocations. `c3c`'s LLVM
RISC-V backend does emit them for this build configuration, so the discard silently
drops real, needed data.

**Fix**: a *self-contained* extra linker script (`got_plt_fix_c3.ld`) using GNU ld's
`INSERT BEFORE <anchor>` directive to splice a new `SECTIONS` block ahead of
`.dram0.data`, reclaiming `.got`/`.got.plt` into a `dram0_0_seg` region **before**
ESP-IDF's discard block gets a chance to eat them. Passed via
`compiler.c.elf.extra_flags=-Wl,-T,<path>` — an *additional* `-T` argument, not an edit
to any installed file.

Two traps along the way:
- Referencing the `dram0_0_seg` region *by name*, assuming ESP-IDF's own `memory.ld`
  would already have declared it by the time our script is parsed, silently created a
  **phantom zero-length region** instead of an error — the linker just accepted it and
  produced wrong addresses, manifesting as the exact same crash symptom as before. Fixed
  by declaring our own `MEMORY { dram0_0_seg (RW) : org = ..., len = ... }` block with
  the address/length formula copied verbatim from the real `memory.ld`, making the
  script fully independent of cross-script parse order.
- A literal `*/` appearing *inside a comment's text* (a file path being referenced in an
  explanation, `esp32c3-libs/*/ld/memory.ld`) prematurely closed the C-style comment
  block and broke the linker script's syntax. Rewording avoided the literal sequence.

**A costly false trail**: at one point the natural-feeling fix was to patch the shared,
installed `sections.ld` directly. This was correctly blocked by the permission system as
an irreversible edit to a file outside the project — and even setting permissions aside,
it's the wrong fix, because it wouldn't survive a toolchain reinstall and wouldn't be
shareable. The self-contained linker script above is strictly better and was the actual
shipped fix.

### 2. Weak symbols never extracted from the static archive

**Symptom**: instruction access fault at `MEPC=0x0` — jumping to a null function
pointer.

**Root cause**: `.a` archive semantics. `ld` only pulls a `.o` member out of a static
archive if something has a **strong** reference to a symbol inside it. C3's own
`panicf`/`default_panic` fallback machinery is `@weak @nostrip` — nothing in the rest of
the program has a *strong* reference to it (by design, so it can be overridden), so `ld`
never extracted those objects from `libmilktea.a` at all. Any code path that fell
through to the weak default resolved to a null function pointer, not the real
implementation.

**Fix**: `-Wl,--whole-archive libmilktea.a -Wl,--no-whole-archive` — force every member
of the archive to be linked regardless of reference strength. `--strip-unused` at the
link stage still removes genuinely dead code afterward, so this isn't as wasteful as it
sounds.

This fix, once adopted, later needed refinement (see bug 6) — force-including
*everything* except `libc.o` turned out to be simpler and more robust than trying to
hand-curate a "minimal set that needs forcing."

### 3. No allocator backing on freestanding RISC-V

**Symptom**: load access fault inside `OnStackAllocator.init`, reached via the
`@stack_mem` macro (used pervasively — `DString`, `string::tformat`, panic message
formatting, etc.).

**Root cause**: `std::core::mem::allocators::thread_allocator` is a `tlocal Allocator`
that, on this target, defaults to `base_allocator()`, which on any non-libc target
resolves to `&NULL_ALLOCATOR` — a stub with no concrete backing at all. C3 *does* have a
special case for this (WASM's `initialize_wasm_mem()`, gated on
`@if(env::FREESTANDING_WASM)`), but no equivalent exists for freestanding riscv32.

**Fix**: `src/milktea/esp_alloc.c3` — install a `SimpleHeapAllocator` (a real allocator
with a proper free list and coalescing, backed by a fixed static arena) as
`thread_allocator`, via an `@init(1)` constructor (highest-priority static
initialization).

This required a small trick to get at `thread_allocator` in the first place, since it's
declared `@private` inside `std::core::mem::allocators`:

> **Module reopening**: C3 resolves `@private` visibility by matching the *declared
> module name*, not by source file location. Declaring a brand-new file as
> `module std::core::mem::allocators @private;` (exact match, including the `@private`
> qualifier) grants it access to that module's private members, even though it lives in
> a totally separate file in our own project tree. Confirmed empirically after two failed
> attempts (`module milktea;` and `module std::core::mem;` — both correctly rejected as
> not visible). This pattern — reopening a stdlib module from your own file to patch in
> platform-specific behavior without touching the stdlib's actual source — turned out to
> be the single most useful trick in this whole project, used repeatedly.

### 4. The `tp` register bug — a genuine c3c/LLVM codegen defect

**Symptom**: TLS-relative loads producing corrupted addresses, reproducing
inconsistently, resistant to every userspace workaround. This was the hardest bug in the
whole project and the reason a hardware JTAG debug rig was set up.

**Background**: RISC-V's `tp` (thread pointer, register `x4`) is architecturally
reserved for TLS-relative addressing. `c3c` generates standard RISC-V "Initial Exec" TLS
accesses for `tlocal` globals: `auipc a1, ...; lw a1, offset(a1); add a1, a1, tp`. Since
we call `main()` directly from ESP-IDF's C startup rather than going through c3c's own
linked `_start`, nothing sets up `tp` before any TLS access runs — so a small C
constructor bootstraps it manually (see "TLS bootstrap" below).

**Root cause, found via real hardware debugging**: even after the C-side bootstrap
correctly set `tp`, TLS lookups kept corrupting. Disassembling the actual fault site via
JTAG/GDB (see "Debugging setup" below) showed the smoking gun: `c3c`'s own generated
code for an unrelated function contained a `li tp, 0` instruction, using `tp` as a
disposable scratch register moments before an unrelated TLS-relative load needed it.
This is because **LLVM's RISC-V backend does not reserve `x4`/`tp` by default** — it's
architecturally special but not automatically protected by the register allocator unless
told to. `c3c` relies on `tp` for its own TLS codegen but never tells LLVM to keep hands
off it, so ordinary generated code is free to clobber it as general-purpose scratch
space, silently corrupting whatever TLS address was live at the time.

No userspace workaround could fix this reliably — the corruption could happen inside
*any* function, at *any* time, wherever the register allocator happened to pick `tp` for
scratch use. The only real fix was at the compiler level.

**Fix**: cloned `c3c` to `~/cousas/c3c` at tag `v0.8.1` (matching the installed compiler
exactly, for eventual upstream submission), and patched
`src/compiler/target.c`'s `target_setup_riscv_abi()` to append LLVM's
`+reserve-x4` target feature to the RISC-V feature string:
```c
// x4/tp is architecturally the RISC-V thread pointer, used by this
// compiler's own TLS codegen (tp-relative addressing for `tlocal`
// globals) — but LLVM's RISC-V register allocator does not reserve it
// by default, so it can be freely clobbered as ordinary scratch space
// by unrelated code, silently corrupting any live tp-based TLS address.
// Reserving it explicitly makes the two consistent.
compiler.platform.features = compiler.platform.features && compiler.platform.features[0]
        ? str_printf("%s,+reserve-x4", compiler.platform.features)
        : "+reserve-x4";
```
Built with `cmake -B build -S . -DCMAKE_BUILD_TYPE=Release -DLLVM_DIR=/opt/homebrew/opt/llvm/lib/cmake/llvm`
against the *same* LLVM version (22.1.7) the released `c3c` 0.8.1 itself uses, to avoid
introducing any other behavioral drift. Verified via `objdump` on the recompiled objects
— zero writes to `tp` anywhere, only the expected TLS-relative reads.

This is intended to be submitted upstream as a proper patch — hence cloning to a
persistent, non-scratch location (`~/cousas/c3c`) rather than a throwaway build dir.

### 5. Debugging setup: JTAG on a second, bare ESP32-C3

The CYD board's exposed connector only routes a CH340 UART (VID `0x1a86`) — no access
to the C5's native USB-JTAG pins. Since the `tp`-register bug above was a genuine
toolchain defect (chip-family agnostic — any RISC-V ESP32 target would reproduce it), a
separate, bare ESP32-C3 dev board with its USB port wired directly to its native
USB-JTAG (VID `0x303a` PID `0x1001`) was connected instead, with no soldering or bridge
firmware needed.

Debug stack used (all already present in the Arduino ESP32 toolchain install, just not
on `$PATH`):
```
OCD=~/Library/Arduino15/packages/esp32/tools/openocd-esp32/v0.12.0-esp32-20250707
GDB=~/Library/Arduino15/packages/esp32/tools/riscv32-esp-elf-gdb/16.3_20250913/bin/riscv32-esp-elf-gdb
$OCD/bin/openocd -s $OCD/share/openocd/scripts -f board/esp32c3-builtin.cfg &
$GDB -batch -ex "target extended-remote :3333" -ex "monitor reset halt" -ex "continue" \
     -ex "bt" -ex "info registers" ...  build_out_c3/sketch.ino.elf
```
A few sharp edges worth remembering:
- `target extended-remote :3333` (and `target remote`) triggers a **reset on attach** in
  this OpenOCD config — you cannot use it to inspect a crash that already happened
  without losing that state. To catch a fault in flight, `reset halt` then `continue`
  and let the hardware's own exception trap halt it, rather than trying to interrupt
  from GDB.
- `riscv32-esp-elf-addr2line -e sketch.ino.elf -f -C <addr>` (also bundled in the
  toolchain, under `esp-rv32/.../bin/`) turned a bare crash PC into an exact
  function+file+line, repeatedly, and was the single highest-leverage debugging tool
  used throughout — cheaper than a JTAG session for anything that isn't a live hang.
- Opening a *second* pyserial connection to a native-USB-CDC board (as opposed to a real
  UART bridge) will often reset the board again via the OS's DTR/RTS auto-toggle on port
  open — don't assume a second `cat`/`monitor` session sees the same boot sequence as
  the first.

### 6. Two residual link-order bugs after "just whole-archive it"

**Symptom A**: the exact same `fopen`/`panicf`-adjacent crash recurring at the same
address, even after the compiler and linker script fixes above.

**Root cause A**: `libc.o` (from the C3 stdlib's libc-backed variant, unused on this
nolibc target but still present among the compiled objects) has weak `fopen`/`puts`/
`malloc` stubs whose *names* collide with ESP-IDF's own weak default implementations of
the same symbols. Force-including it via whole-archive let its stubs win symbol
resolution over ESP-IDF's real ones.

**Fix**: exclude `libc.o` specifically from the whole-archived set (see build step 2
above).

**Symptom B**: after excluding `libc.o`, a *different* null-pointer jump appeared, inside
`DString.appendf` calling `.dyn_search` — a weak, auto-generated dynamic-dispatch helper
returning null.

**Root cause B**: an earlier, more surgical fix had tried to hand-curate exactly which
objects needed force-inclusion (a `libmilktea_lazy.a` with only a hand-picked subset
whole-archived) — that curated subset excluded some object needed for correct dynamic
type registration.

**Fix**: abandoned the curated-subset approach entirely. Whole-archive **everything**
except `libc.o` — eliminating the whole class of "which specific weak symbol needs
forcing this time" bugs, at the cost of some link-time size bloat (mitigated by
`--strip-unused=yes` at the final link stage).

### 7. Two FreeRTOS tasks sharing one TLS block (this session)

**Symptom**: a "Stack protection fault" whose reported stack bounds (`0x3fc911f0 -
0x3fc91a20`, ~2KB) matched *neither* the old nor the new requested task stack size
(16KB, then 64KB) — a red flag that the reported crash state itself was corrupted, not
just a genuine overflow.

**Root cause**: the C-side TLS bootstrap (`shim.c`) originally had a single static
`c3_tls_block[64]` buffer, and *both* `milkteaTask` and the separate FreeRTOS reader
task (spawned to replace `std::thread`, which has no riscv32 backend) called
`c3_tls_activate()`, pointing their `tp` at the **same shared buffer**. Since `tlocal`
state — critically, the temp allocator's push/pop bookkeeping (`current_temp`,
`top_temp`) — lives in that block, two real concurrent FreeRTOS threads were racing on
it. The corruption from that race is what produced the nonsensical stack-bounds readout;
by the time it manifested as a "stack fault," the actual damage had already happened
elsewhere.

**Fix**: `c3_tls_new()` — each task now allocates (`pvPortMalloc`) and initializes its
*own* private TLS block on entry, instead of reactivating the single shared boot-time
block:
```c
void c3_tls_new(void) {
    unsigned char *block = (unsigned char *)pvPortMalloc(c3_tls_block_size);
    memcpy(block, _thread_local_data_start, c3_tls_tdata_size);
    memset(block + c3_tls_tdata_size, 0, c3_tls_tbss_size);
    __asm__ volatile("mv tp, %0" :: "r"(block));
}
```
After this fix, the reported stack bounds on the next crash correctly matched the
actual requested task stack size (~65KB) for the first time — confirming the earlier
"2KB" readout really had been corrupted memory, not a real small stack.

### 8. Silent panics: `io::stderr()` has no backing on nolibc

**Symptom**: after fix 7, crashes stopped corrupting memory, but the firmware started
*hanging silently* instead of crashing loudly — no Guru Meditation dump, no panic
message, nothing on serial, JTAG showing it halted somewhere inside C3's own
`panicf → default_panic → fprint` call chain (found via `addr2line` on the live-halted
PC).

**Root cause**: `std::io`'s nolibc variant (`module std::io @if(!env::LIBC)`) declares
`File stdout_file; File stderr_file;` as plain zero-initialized `File` structs — valid
per C3's "zero is initialization" (ZII) design principle for *most* types, but these are
never actually opened against any real fd/backing on this target. `default_panic()`'s
own message-printing path (`io::eprint(...)` → `fprint(io::stderr(), ...)`) writes
through this null-backed `File`, faulting *while trying to report the original panic* —
which is why the real, underlying panic message was never visible on serial, no matter
how many crashes were captured.

**Fix**: override C3's panic dispatch function pointer entirely
(`std::core::builtin::panic`, itself a public global — `PanicFn panic = &default_panic;`
— overridable from any module) with a handler that prints via a raw C helper calling the
ESP-IDF ROM's own `esp_rom_printf`, bypassing `io::File`/allocators entirely so it stays
usable even if the rest of the runtime is in a bad state at panic time:
```c3
module milktea;
import std::core::builtin;
extern fn void esp32_panic_print(char* data, int len);
extern fn void esp32_panic_halt();

fn void esp32_panic(String message, String file, String function, int line) {
    // ...raw byte-by-byte print via esp32_panic_print...
    esp32_panic_halt();
}

fn void esp32_panic_init() @init(2) { builtin::panic = &esp32_panic; }
```
One more wrinkle: the natural `while(true){}` for the final halt, written in C3, was
itself flagged by `c3c`'s **safe-mode infinite-loop instrumentation** — which panics on
detecting an infinite loop — producing a panic-inside-a-panic storm. The halt had to be
moved into a small C function (`esp32_panic_halt`, using `wfi` in an assembly loop),
outside that instrumentation's reach.

This fix was the single biggest visibility unlock in the whole project — every bug found
afterward (9, 10) was diagnosed directly from a legible panic message on serial, instead
of blind JTAG archaeology.

### 9. `thread_allocator` unset again per-task (self-inflicted by fix 7)

**Symptom**: immediately after fix 8 made panics visible, the very first one read:
`Unexpected fault 'mem::OUT_OF_MEMORY' was unwrapped! in calloc (alloc.c3:79)` —
despite an allocator arena that clearly had room (verified by instrumenting the
allocator's own block-request function to log every call).

**Root cause**: fix 7's introduction of *fresh, private, per-task* TLS blocks had a side
effect nobody had accounted for: `esp32_mem_init()` (the constructor that assigns
`thread_allocator = &esp32_heap_allocator`) is an `@init(1)` constructor that runs
**exactly once**, during the very first, boot-time-only static-init phase — mutating
*that one* TLS block. Every new task's `c3_tls_new()` now copies its TLS block fresh
from the compiled-in `.tdata` **static initial image**, which has no memory of that
runtime mutation. So `milkteaTask`'s private copy of `thread_allocator` was back to its
unbacked default (`base_allocator()` → `NULL_ALLOCATOR`) — and the instrumented
allocator function was never even being called, because the failing allocation wasn't
going through it at all.

Confirmed by instrumenting `esp32_block_alloc` to log every call (size + running total)
via `esp_rom_printf` — this is what proved the failing `calloc` call never reached our
arena allocator in the first place, ruling out "just too small" and pointing straight at
"wrong allocator entirely."

**Fix**: added `esp32_mem_activate()`, exported for C linkage
(`@export("esp32_mem_activate")`), that just re-does the assignment, and call it from
`c3_tls_new()` itself — so every task's fresh TLS block gets `thread_allocator`
re-pointed immediately after its `tp` is set, not just the original boot context.

### 10. `temp_base_allocator`: a non-tlocal global stuck at `NULL_ALLOCATOR` forever

**Symptom**: after fix 9, a *different*, more specific panic:
`Use '@pool_init()' to enable the temp allocator on a new thread. A temp allocator is
only implicitly created on the main thread.` — C3's own stdlib actually anticipated
this exact class of bug and has a real error message for it.

**Root cause**: `auto_create_temp` (a `tlocal bool`, gating whether the temp allocator
system is allowed to lazily create itself) is set `true` by another one-shot boot
constructor (`allow_implicit_temp_allocator_on_load_thread() @init(1)`) — same class of
bug as fix 9, fixed the same way (re-set it per-task in `esp32_mem_activate()`).

But there was a second, subtler layer underneath: `temp_base_allocator` — the allocator
the temp-allocator system uses to grow *its own* backing arena — is declared as a plain,
**non-tlocal** global (`Allocator temp_base_allocator @private = base_allocator();` in
`private/allocators_temp.c3`), initialized **once, at program load**, to
`base_allocator()` = `NULL_ALLOCATOR` on this nolibc target. Because it isn't `tlocal`,
it can't be fixed per-task the way `thread_allocator` was — but also, crucially, it
*doesn't need to be*: fixing it once, in the original `@init(1)` boot constructor, fixes
it for every task for the program's whole lifetime, since there's only one instance of
it, ever.

**Fix**: added one line to the existing boot-time `esp32_mem_init()`:
```c3
temp_base_allocator = &esp32_heap_allocator;
```
Also had to reduce the temp allocator's own default size request — `c3c`'s default
`--memory-env=normal` asks for a 256KB temp pool on first use, far larger than any
static arena that fits alongside everything else in ESP32-C3's ~400KB SRAM. Recompiling
with `--memory-env=small` (32KB default pool) fixed the size mismatch outright.

## Diagnostic techniques that paid off repeatedly

- **`addr2line` on a captured crash PC** was, by a wide margin, the highest
  value-per-minute tool in the whole project — turning a bare hex address into an exact
  function, file, and line number, every single time, with zero setup cost beyond having
  the matching `.elf` on hand.
- **Instrumenting the allocator itself** (logging every raw block request: size,
  running total, and capacity, via `esp_rom_printf`) was what discriminated "genuine
  leak" from "wrong allocator being used" in bug 9/10 — a hypothesis that looked
  extremely plausible from the symptoms alone (OOM at the same-ish arena fill level
  regardless of arena size) turned out to be wrong, and only the instrumentation caught
  it. **When a fault repeats identically after resizing the resource involved, that's
  usually a sign the resize didn't reach the actual failure path at all** — not that the
  resize was insufficient.
- **Module reopening** (`module std::core::mem::allocators @private;` in a totally
  separate file) was the mechanism that made almost every fix in this log possible
  without ever touching the vendored stdlib source directly — worth remembering as a
  general C3 technique, not just an ESP32-specific trick.
- **JTAG was reserved for genuinely stuck states** (hangs, or corruption whose symptom
  location wasn't the actual bug location) — every fault that produced a clean stack
  trace or panic message was cheaper to diagnose from a serial capture + `addr2line`
  alone. The `tp`-register bug (4) is the one case in this whole project that truly
  required hardware-level register inspection to find; everything else was solvable
  from software-visible symptoms once panics were made visible (bug 8).

## Constraints that shaped the approach

- **No edits to the shared, installed Arduino/ESP-IDF toolchain files.** Every fix that
  might naturally have been "just patch `sections.ld`" instead became a project-local,
  additive fix (an extra `-T` linker script, a project-local compiler clone, files that
  reopen stdlib modules rather than editing them). This constraint was stated explicitly
  partway through the project after an early attempt to directly patch a shared file was
  correctly blocked — and turned out, in every case, to lead to a *better* fix anyway
  (more portable, survives toolchain reinstalls, and is the version that's actually
  shippable/reviewable as a self-contained project).
- **The `c3c` compiler fix lives at `~/cousas/c3c`**, checked out at the exact tag
  matching the installed release compiler (`v0.8.1`), specifically so it can become a
  clean upstream patch submission later — not a throwaway local hack.

## State at the end of this session

**It runs.** The vendored milktea `counter` example executes natively on the ESP32-C3
and renders a correct first frame — a rounded-border box with a cyan `Counter: 0` and the
`Use ↑↓ to change, q to quit` hint — emitted as proper ANSI (`\e[?25l\e[H\e[2J`, truecolor
SGR `\e[38;2;0;215;255m`, box-drawing glyphs, per-row `\e[N;1H` cursor positioning). The
whole stack works end to end: C3-compiled `main()` → `@run` → `Program.run` → `model.init`
→ window-size dispatch → xray differential renderer → a 2018-byte frame written to `fd 1`.
All ten bugs above are fixed and in place in this repo.

### Bug 11. The "silent hang" was never a hang — wrong serial endpoint

The previously-noted "quiet board" was a **diagnostic artifact, not a bug**. Two things
masked a fully-working program:

- **Symptom**: past allocator/temp-allocator init, nothing more appeared on serial — no
  rendered frame, and (the tell we'd missed) not even `setup()`'s `Serial.println` banner
  or any `loop()` heartbeat.
- **Root cause**: on the ESP32-C3, **Arduino `Serial` (USB-CDC / HWCDC) and
  `esp_rom_printf` (USB-Serial-JTAG) are two different endpoints.** Our capture was
  reading only the ROM-printf channel. Everything routed through `esp_rom_printf`
  (`c3_tls_init`, `alloc_log`, the panic printer) showed up; everything through Arduino
  `Serial` — including the drained frame in `loop()` — did not. The frame was correctly
  rendered and written to `fd 1` → `out_buf` the whole time; it was just draining to a
  `Serial` channel we weren't listening on.
- **How it was found**: bisected `Program.run` with cheap `esp_rom_printf` trace markers
  (a `dbg()` helper reopened into `module milktea`, see `esp_panic.c3`), then temporarily
  echoed the `esp32_write(fd 1, …)` payload through `esp_rom_printf` — which dumped the
  full ANSI frame and proved the render pipeline was healthy. No JTAG needed.
- **Takeaway / fix for the C5**: to make Arduino `Serial` usable, enable *USB CDC On Boot*
  in the FQBN (or route output through UART0). For the CYD target it's moot — the frame
  goes to the LovyanGFX cell renderer, not `Serial` — but it's worth knowing the two USB
  console interfaces are distinct when a board "goes quiet."

**Reproduce**: `./build.sh flash` from the repo root (the pipeline above, scripted), then
read serial with the DTR/RTS toggle in step 4. Note the clean-baseline firmware drains the
frame to Arduino `Serial`; to see it on the ROM-printf channel, re-add the one-line payload
echo in `esp32_write`.

## Open items for next time

1. ~~Diagnose the current silence.~~ **Done** — see Bug 11: it was the wrong serial
   endpoint, not a hang. The program renders correctly. Next up is the display bridge.
2. Bridge the ANSI-rendered frames into the existing LovyanGFX Cell-diff renderer built
   earlier in this project, instead of dumping raw ANSI to `Serial`.
3. Submit the `+reserve-x4` fix upstream to the `c3c` project — the patch itself is
   small and self-contained (`src/compiler/target.c`, `target_setup_riscv_abi()`); it
   just needs a proper PR/issue write-up referencing the LLVM RISC-V target-feature
   mechanism and the specific TLS-clobber symptom that surfaced it.
4. ~~Re-verify the whole recipe on the actual target board (ESP32-C5 / CYD).~~ **Done** —
   `counter.c3` renders correctly on the real ESP32-C5. Specifics that mattered:
   - **Linker script (`got_plt_fix_c5.ld`)**: the C5 has a single unified RWX `sram_seg`
     (`org=0x40800000, len=0x4084E5A0-0x40800000`), not the C3's split `dram0_0_seg`. Use
     the *self-contained* MEMORY-block pattern (declare `sram_seg` with identical org/len),
     NOT a cross-script reference to the region by name — the latter produced a
     silently-mislinked "phantom region." **Verify with `readelf -S`**: `.got`/`.got.plt`
     must have VMAs inside `[0x40800000, 0x4084E5A0)` and nonzero size (`build.sh` now
     prints this automatically as step 3b). Confirmed at `0x4080d180`/`0x4080d188`.
   - **FQBN** `esp32:esp32:esp32c5` (arduino-esp32 core 3.3.7).
   - **Upload baud**: force `--upload-property upload.speed=115200`; the default 921600
     makes the chip stop responding mid-flash on this USB-UART bridge.
   - **Serial**: unlike the C3's native USB-CDC, the C5 CYD is a USB-UART bridge, so
     `esp_rom_printf` and Arduino `Serial` share UART0 — Bug 11's endpoint split does not
     recur; the `loop()`-drained frame appears directly on the same port.
   - Harmless boot warning: `MSPI Timing: Failed to allocate dummy cacheline for PSRAM` —
     the CYD-C5 config expects PSRAM; does not affect the PoC.
   - Build/flash: `./build.sh c5 flash`.
5. Consider whether the "reopen a stdlib module from your own file" pattern used
   throughout (`esp_alloc.c3`, `esp_panic.c3`) is worth writing up as a general C3
   platform-porting technique, independent of this specific ESP32 project — it's the
   single most reusable idea to come out of this.
