module milktea;

import xray;

// Display bridge: exposes the live rendered frame (the xray ScreenBuffer the
// running Program renders into) to the Arduino/LovyanGFX side over a tiny C
// ABI, so the .ino can paint cells straight to the ST7789 TFT instead of
// draining ANSI over Serial. Mirrors the standalone matrix-rain PoC's
// xray_get_cell_diff pattern, but reads milktea's own renderer buffer.

// Convert an xray Color to RGB565. TRUECOLOR uses its r/g/b directly; any
// other kind (NONE/TRANSPARENT/ANSI/ANSI256) falls back to a sensible
// default — white for foreground, black for background — which is all the
// counter example needs (its colors are truecolor + default).
fn ushort color_to_565(xray::Color c, bool is_fg) @local
{
	uint r; uint g; uint b;
	if (c.kind == xray::ColorKind.TRUECOLOR) {
		r = (uint)c.r; g = (uint)c.g; b = (uint)c.b;
	} else {
		r = is_fg ? 255 : 0;
		g = is_fg ? 255 : 0;
		b = is_fg ? 255 : 0;
	}
	return (ushort)(((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3));
}

// Grid dimensions of the live frame (0 if no program is running yet).
fn int esp32_cell_cols() @export("esp32_cell_cols")
{
	if (g_program == null || g_program.renderer == null || g_program.renderer.screen == null) return 0;
	return (int)g_program.renderer.screen.width;
}

fn int esp32_cell_rows() @export("esp32_cell_rows")
{
	if (g_program == null || g_program.renderer == null || g_program.renderer.screen == null) return 0;
	return (int)g_program.renderer.screen.height;
}

// Packs the cell at (col,row) of the live frame into a u64:
//   bits  0..20  Unicode codepoint (21 bits)
//   bits 21..36  foreground color as RGB565 (16 bits)
//   bits 37..52  background color as RGB565 (16 bits)
// Returns 0 when there is no active program/renderer or (col,row) is out of
// range (codepoint 0 = "nothing to draw", treated as blank by the caller).
fn ulong esp32_cell_packed(int col, int row) @export("esp32_cell_packed")
{
	if (g_program == null) return 0;
	xray::Renderer* r = g_program.renderer;
	if (r == null || r.screen == null) return 0;
	xray::ScreenBuffer* sb = r.screen;
	if (col < 0 || row < 0 || col >= (int)sb.width || row >= (int)sb.height) return 0;

	xray::Cell* c = &sb.cells[(sz)row * sb.width + (sz)col];
	uint cp = ' ';
	xray::utf8_decode(c.content_str(), &cp);

	ulong fg = color_to_565(c.style.fg, true);
	ulong bg = color_to_565(c.style.bg, false);
	return ((ulong)cp & 0x1FFFFF) | (fg << 21) | (bg << 37);
}
