# Running C3/milktea on Xtensa ESP32 via WAMR — exploration notes

Context: the native milktea stack (see `learnings.md`) is built with a patched `c3c`
targeting **RISC-V** ESP32 (C3/C5). The question that opened this note: could the same
C3 code run on a classic **Xtensa** ESP32 (e.g. ESP32 PICO-V3-02, LX6) *without* the
compiler-toolchain project that native Xtensa would require?

## Why native Xtensa is the hard path

- The whole approach depends on `c3c` (LLVM-only) emitting native machine code for the
  target CPU. `c3c` lists `elf-xtensa` and has the plumbing gated behind
  `#ifdef XTENSA_ENABLE` (`src/compiler/target.c:1957`), but our current build errors with
  *"Xtensa support is not available with this LLVM version"* — the linked LLVM has no
  Xtensa backend registered.
- The only real native route is: build **Espressif's LLVM fork**
  (`github.com/espressif/llvm-project`, mature Xtensa backend) and rebuild `c3c` with
  `-DXTENSA_ENABLE` against it. Works, but it's a full LLVM-fork build — a side project.
- You **cannot** dodge this by compiling C3 with LLVM and linking the `.o` into a
  gcc/Xtensa build: object files are finished, ISA-specific machine code; `ld` resolves
  symbols, it does not translate. Cross-ISA linking fails on ELF machine-type mismatch.
- The LLVM-IR bridge (`c3c --emit-llvm` → Xtensa `llc`) doesn't escape the fork either
  (the Xtensa `llc` *is* the fork), and adds LLVM-version-incompatibility and
  baked-in-datalayout/ABI landmines. Not worth it.

## The fork-free alternative: C3 → WASM → WAMR interpreter

```
c3c --target wasm32   →   milktea.wasm   →   WAMR (interpreter) on ESP32 Xtensa
```

- `c3c` ships `wasm32`/`wasm64` targets **in the current build** — no fork, no rebuild.
- **WAMR** (WebAssembly Micro Runtime, Bytecode Alliance) officially runs on ESP32
  including Xtensa; Espressif provides an esp-idf component for it.
- The shim (FreeRTOS threads, synthetic tty, allocator, panic) moves from *linked C* to
  **wasm host-function imports** — the runtime injects them into the module. Different
  porting shape than the native shim, but conceptually the same surface.

## Performance: how much slower?

WAMR has several execution modes with very different speed **and** toolchain needs:

| Mode | Speed vs native | Needs Espressif LLVM fork? |
|---|---|---|
| **AOT** (wasm → native ahead of time) | ~1.4–1.6× native (~40–60% slower) | ✅ Yes — AOT for Xtensa uses the LLVM Xtensa backend → back to the fork |
| **"Fast" interpreter** | ~4–10× slower on compute-heavy code (workload-dependent) | ❌ No — pure C runtime, existing toolchain |
| Classic interpreter | ~1.5× slower again than the fast interpreter | ❌ No |

Key catch: **AOT (the near-native mode) needs the Xtensa LLVM backend**, so it circles
right back to the fork. The only genuinely fork-free WAMR mode is the **interpreter**, at
~4–10× native.

### Why ~4–10× is likely fine for *this* workload

milktea is a **TUI** — the hot path is diffing a cell grid, string formatting, and
pushing ANSI/pixels. It's I/O- and latency-bound, not compute-bound. There's no tight
numeric kernel where interpreter overhead compounds:

- A frame that's ~200µs native taking ~1–2ms interpreted is imperceptible on a doorbell
  UI that refreshes on button presses.
- Where interpreter overhead *would* bite: heavy float math, big loops, DSP, crypto —
  none of which milktea does.

So the interpreter is viable **specifically because milktea isn't compute-bound.** For a
numeric workload the recommendation would flip to the fork or to RISC-V.

## Decision summary

- Want **fork-free + native code**? Can't have both — pick one.
- **Fork-free (WAMR interpreter):** ~4–10× on compute, almost certainly fine for a TUI,
  zero toolchain surgery — cost is rewriting the shim as wasm host imports.
- **Near-native (WAMR AOT *or* native `c3c`):** either way you're building Espressif's
  LLVM; at that point native `c3c` (`-DXTENSA_ENABLE`) is cleaner than AOT-wasm.
- **RISC-V ESP32 (C3/C5/C6/H2/P4):** avoids all of the above; remains the low-friction
  path and where the current native build already runs.

## Open questions if we pursue the WAMR interpreter route

1. Map the milktea shim surface (FreeRTOS tasks/mutex/cond, synthetic tty read/write,
   `esp_timer`, allocator hooks) to WAMR host-function imports — how much of the existing
   C shim in `sketch/src/milktea_esp/shim.c` translates 1:1 vs needs rework for the wasm
   import ABI.
2. Confirm `c3c --target wasm32` produces a module that runs standalone (no wasi
   assumptions we can't satisfy) — the nolibc/allocator-reopening tricks may need a
   wasm-specific variant.
3. WAMR memory model: linear memory sizing on a ~few-hundred-KB-RAM Xtensa part; whether
   the 160KB static arena approach maps onto wasm linear memory cleanly.
4. Measure an actual frame render time under the interpreter on hardware before committing
   — validate the "TUI is I/O-bound so it's fine" assumption empirically.

## Sources

- c3c compiler — https://github.com/c3lang/c3c
- Espressif LLVM fork — https://github.com/espressif/llvm-project
- WAMR — https://github.com/bytecodealliance/wasm-micro-runtime
- WAMR Performance wiki — https://github.com/bytecodealliance/wasm-micro-runtime/wiki/Performance
- Fast WebAssembly Interpreter design in WAMR (Intel) — https://www.intel.com/content/www/us/en/developer/articles/technical/webassembly-interpreter-design-wasm-micro-runtime.html
- Performance of WebAssembly runtimes in 2026 — https://00f.net/2026/06/23/webassembly-runtimes-2026/
- Potential of WebAssembly for Embedded Systems (arXiv) — https://arxiv.org/pdf/2405.09213
