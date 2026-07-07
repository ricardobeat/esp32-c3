module milktea;
import std::core::builtin;

// c3's default panic handler (std::core::builtin::default_panic) writes to
// io::stderr(), which on this nolibc target is a zero-initialized File
// (std::io::stderr_file) never wired to a real fd/backing — writing to it
// null-derefs, so the ORIGINAL panic message never reaches serial and we
// just see a silent fault inside default_panic/fprint instead. Overriding
// the `panic` function pointer to print via the ESP-IDF ROM's raw printf
// (esp32_panic_print, in shim.c) sidesteps io::File entirely so panics are
// actually visible.
extern fn void esp32_panic_print(char* data, int len);
extern fn void esp32_panic_halt();

fn void esp32_panic(String message, String file, String function, int line)
{
	esp32_panic_print("\r\n*** C3 PANIC: ".ptr, 16);
	esp32_panic_print(message.ptr, (int)message.len);
	esp32_panic_print(" in ".ptr, 4);
	esp32_panic_print(function.ptr, (int)function.len);
	esp32_panic_print(" (".ptr, 2);
	esp32_panic_print(file.ptr, (int)file.len);
	esp32_panic_print(":".ptr, 1);
	char[16] linebuf;
	int n = 0;
	uint l = (uint)line;
	if (l == 0) { linebuf[n++] = '0'; }
	while (l > 0 && n < 16) { linebuf[n++] = (char)('0' + (l % 10)); l /= 10; }
	char[16] rev;
	for (int i = 0; i < n; i++) rev[i] = linebuf[n - 1 - i];
	esp32_panic_print((char*)&rev, n);
	esp32_panic_print(")\r\n".ptr, 3);
	esp32_panic_halt();
}

// Cheap serial trace marker (goes straight to ROM printf, bypasses the
// synthetic stdout pipe) — used to bisect where run() stalls on hardware.
fn void dbg(String s)
{
	esp32_panic_print("[dbg] ".ptr, 6);
	esp32_panic_print(s.ptr, (int)s.len);
	esp32_panic_print("\r\n".ptr, 2);
}

fn void esp32_panic_init() @init(2)
{
	builtin::panic = &esp32_panic;
}
