/* ESP-IDF's sections.ld unconditionally discards .got/.got.plt, assuming
 * GCC-compiled static images never need them (see esp-idf issue GCC-382).
 * c3c's LLVM backend does emit relocations expecting a real .got.plt for
 * this build, so reclaim it before the DISCARD block gets a chance to eat
 * it. INSERT BEFORE splices this into the primary sections.ld script at
 * the named anchor without needing to patch the (shared, unversioned)
 * installed toolchain files.
 *
 * We declare our own MEMORY block here (rather than referencing the one in
 * ESP-IDF's memory.ld by name) so this script is fully self-contained and
 * doesn't depend on parse-order between separate -T script arguments —
 * referencing an as-yet-undeclared region name from another script produced
 * a silently-wrong phantom region in testing. The address/length below is
 * copied from esp32c3-libs' memory.ld dram0_0_seg entry; a harmless
 * "redeclaration" warning is expected once the real memory.ld is also read.
 */
MEMORY
{
  dram0_0_seg (RW) : org = (0x3FC7C000 + 0x4000), len = 0x403CE710 - (0x4037C000 - 0x3FC7C000) - (0x3FC7C000 + 0x4000)
}
SECTIONS
{
  .got.plt : { *(.got.plt) } > dram0_0_seg
  .got : { *(.got) } > dram0_0_seg
} INSERT BEFORE .dram0.data
