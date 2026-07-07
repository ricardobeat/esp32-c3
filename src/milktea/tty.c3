module milktea;

faultdef TTY_GETATTR_FAILED, TTY_SETATTR_FAILED;

const int STDIN_FILENO  = 0;
const int STDOUT_FILENO = 1;
const int TCSANOW       = 0;
const short POLLIN      = 1;

// TIOCGWINSZ is provided by <sys/ioctl.h> in tty_winsize.c — not needed here.
// SIGWINCH is 28 on both macOS and Linux.
const int SIGWINCH = 28;

extern fn int esp32_tcgetattr(int fd, char* termios_buf);
extern fn int esp32_tcsetattr(int fd, int flags, char* termios_buf);
extern fn int esp32_cfmakeraw(char* termios_buf);
extern fn int esp32_poll(void* fds, ulong nfds, int timeout);
extern fn sz esp32_read(int fd, void* buf, sz nbytes);
extern fn sz esp32_write(int fd, void* buf, sz nbytes);
extern fn int c3_get_winsize(int fd, ushort* row, ushort* col);
extern fn sz c3_time_ms();
extern fn double c3_sin(double x);
extern fn double c3_cos(double x);
extern fn int rand();
extern fn void srand(uint seed);
extern fn int c3_list_dir(char* path, char* names, int* is_dirs, int max_entries);
extern fn long c3_time_ms_long();
extern fn void* esp32_signal(int signum, void* handler);
extern fn char* esp32_getenv(char* name);
extern fn int esp32_raise(int signum);
extern fn int esp32_kill(int pid, int signum);
extern fn int esp32_getpid();

struct TtyState {
	char[256] termios_buf;
}

struct PollFd {
	int fd;
	short events;
	short revents;
}

struct WinSize {
	ushort ws_row;
	ushort ws_col;
	ushort ws_xpixel;
	ushort ws_ypixel;
}

fn WinSize get_window_size() {
	WinSize ws;
	// Try stdout first, then stdin



	if (c3_get_winsize(STDOUT_FILENO, &ws.ws_row, &ws.ws_col) != 0) {
		c3_get_winsize(STDIN_FILENO, &ws.ws_row, &ws.ws_col);
	}
	return ws;
}

bool g_win_resized = false;

// g_saved_tty stores the pre-raw-mode terminal state so signal handlers can restore it.
TtyState g_saved_tty;
bool g_tty_saved = false;
// g_in_alt_screen lets the signal handler exit alt screen if needed.



bool* g_in_alt_screen_ptr = null;

const int SIGINT  = 2;
const int SIGTERM = 15;

fn void sigwinch_handler(int sig) {
	g_win_resized = true;
}

// fatal_signal_handler restores the terminal and re-raises the signal with default action.
fn void fatal_signal_handler(int sig) {
	// Restore TTY raw mode
	if (g_tty_saved) {
		esp32_tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_tty.termios_buf[0]);
	}
	// Exit alt screen if active
	if (g_in_alt_screen_ptr != null && *g_in_alt_screen_ptr) {
		// write alt-screen-off and show-cursor directly (avoid calling render fns)
		char[] alt_off = (char[])"\x1b[?1049l\x1b[?25h";
		sz written     = 0;
		while (written < alt_off.len) {
			sz n = esp32_write(STDOUT_FILENO, &alt_off[written], alt_off.len - written);
			if (n <= 0) break;
			written += n;
		}
	} else {
		// Inline mode: show cursor
		char[] show = (char[])"\x1b[?25h";
		esp32_write(STDOUT_FILENO, &show[0], show.len);
	}
	// Reset signal to default and re-raise so the process exits with correct status
	esp32_signal(sig, null);
	esp32_raise(sig);
}

fn void setup_signals(TtyState saved, bool* in_alt_screen) {
	g_saved_tty = saved;
	g_tty_saved = true;
	g_in_alt_screen_ptr = in_alt_screen;
	esp32_signal(SIGWINCH, &sigwinch_handler);
	esp32_signal(SIGINT, &fatal_signal_handler);
	esp32_signal(SIGTERM, &fatal_signal_handler);
}

fn TtyState? raw_mode_enter() {
	TtyState saved;

	if (esp32_tcgetattr(STDIN_FILENO, &saved.termios_buf[0]) < 0) {
		return TTY_GETATTR_FAILED~;
	}

	char[256] raw = saved.termios_buf;
	esp32_cfmakeraw(&raw[0]);

	if (esp32_tcsetattr(STDIN_FILENO, TCSANOW, &raw[0]) < 0) {
		return TTY_SETATTR_FAILED~;
	}

	return saved;
}

fn void raw_mode_restore(TtyState saved) {
	esp32_tcsetattr(STDIN_FILENO, TCSANOW, &saved.termios_buf[0]);
}

fn sz time_ms() {
	return (sz)c3_time_ms();
}

fn sz read_stdin_timeout(char[] buf, int timeout_ms) {
	if (buf.len == 0) return 0;

	PollFd pfd;
	pfd.fd = STDIN_FILENO;
	pfd.events = POLLIN;
	pfd.revents = 0;

	int poll_result = esp32_poll(&pfd, 1, timeout_ms);
	if (poll_result <= 0) return 0;

	sz n = esp32_read(STDIN_FILENO, &buf[0], buf.len);
	if (n < 0) return 0;
	return n;
}

fn sz read_stdin(char[] buf) {
	return read_stdin_timeout(buf, 50);
}

fn void write_stdout(char[] bytes) {
	sz written = 0;
	while (written < bytes.len) {
		sz n = esp32_write(STDOUT_FILENO, &bytes[written], bytes.len - written);
		if (n <= 0) break;
		written += n;
	}
}