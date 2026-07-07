/* ESP-IDF's sections.ld unconditionally discards .got/.got.plt, assuming
 * GCC-compiled static images never need them (see esp-idf issue GCC-382).
 * c3c's LLVM backend does emit relocations expecting a real .got.plt for
 * this build, so reclaim it into sram_seg before the DISCARD block below
 * gets a chance to eat it. INSERT BEFORE splices this into the primary
 * sections.ld script at the named anchor without needing to patch it.
 */
SECTIONS
{
  .got.plt : { *(.got.plt) } > sram_seg
  .got : { *(.got) } > sram_seg
} INSERT BEFORE .dram0.data
