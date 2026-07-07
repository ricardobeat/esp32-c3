/* ESP32-C5 variant of the .got/.got.plt reclaim (see got_plt_fix_c3.ld for
 * the full rationale). ESP-IDF's sections.ld unconditionally discards
 * .got/.got.plt (GCC-382); c3c's LLVM backend emits relocations that need a
 * real .got.plt, so we splice these sections in before the DISCARD block via
 * INSERT BEFORE.
 *
 * Unlike the C3 (split dram0_0_seg), the C5 has a single unified RWX data
 * region `sram_seg`. We declare it self-contained here with the SAME
 * org/len as the core's own memory.ld (org=0x40800000,
 * len=0x4084E5A0-0x40800000) — this avoids the "phantom region" failure
 * mode that referencing an as-yet-undeclared region name across separate -T
 * scripts produced in testing, while keeping the redeclaration identical to
 * the real region so it can't shrink/reposition the primary data area. A
 * harmless "redeclaration of memory region sram_seg" warning is expected.
 *
 * VERIFY after linking: readelf -S on the .elf must show .got/.got.plt with
 * VMAs inside [0x40800000, 0x4084E5A0) and nonzero size. If they land at 0
 * or outside sram, this script silently mis-linked.
 */
MEMORY
{
  sram_seg (RWX) : org = 0x40800000, len = 0x4084E5A0 - 0x40800000
}
SECTIONS
{
  .got.plt : { *(.got.plt) } > sram_seg
  .got : { *(.got) } > sram_seg
} INSERT BEFORE .dram0.data
