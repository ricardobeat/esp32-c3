// ESP32 backend for milktea's tty.c3 externs + a FreeRTOS-based
// replacement for c3's std::thread (which has no riscv32/freestanding
// backend). fd 0 is a synthetic "stdin" fed by esp_input_push() from
// button/key code on the Arduino side; fd 1 ("stdout") is forwarded to
// esp_output_push(), which the render side drains.

#include <string.h>
#include <math.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"
#include "esp_timer.h"

// ---- C3 TLS bootstrap ----
//
// c3c generates standard RISC-V "Initial Exec" TLS accesses for tlocal
// globals (e.g. std::core::mem::allocators::thread_allocator): tp + GOT-held
// offset. That assumes something has pointed `tp` at a valid TLS block
// before any such access runs — normally c3c's own linked _start does this,
// but we call main() directly from ESP-IDF's C startup, so tp is whatever
// FreeRTOS/ESP-IDF left it as (not a C3 TLS block), and any access faults.
//
// Two constructors are needed, not one: static initializers (.init_array,
// which include c3c's own `.c3_dynamic_register` calls and our
// esp32_mem_init) run automatically very early, before any FreeRTOS task
// exists — this constructor (priority 1, and placed on the link line before
// libmilktea.a so it runs first within that priority tier) covers that
// window. But a *newly created* FreeRTOS task gets a fresh tp, not one
// inherited from the context that created it (context-switch save/restore
// only applies to a task that's already running) — so milkteaTask must
// re-point tp at the same block via c3_tls_activate() before calling main().
extern char _thread_local_data_start[];
extern char _thread_local_bss_start[];
extern char _thread_local_bss_end[];

// This is the block for the boot-time context only (before any FreeRTOS
// task exists). Each *task* gets its own block via c3_tls_new() instead of
// reusing this one — tlocal state (e.g. the temp allocator's current/top
// pointers) is per-thread by definition, and two real FreeRTOS tasks
// pointing tp at the same block means they stomp each other's tlocal
// bookkeeping, corrupting memory in ways that show up as unrelated-looking
// stack/heap faults far from the actual race.
static _Alignas(16) unsigned char c3_tls_block[64];

static size_t c3_tls_tdata_size, c3_tls_tbss_size, c3_tls_block_size;

void c3_tls_activate(void) {
    __asm__ volatile("mv tp, %0" :: "r"(c3_tls_block));
}

// Allocates and activates a fresh, private TLS block for the calling task.
// Must be called once at the start of every new FreeRTOS task that runs any
// C3 code (a task's tp is not inherited from its creator).
extern void esp32_mem_activate(void);

void c3_tls_new(void) {
    unsigned char *block = (unsigned char *)pvPortMalloc(c3_tls_block_size);
    memcpy(block, _thread_local_data_start, c3_tls_tdata_size);
    memset(block + c3_tls_tdata_size, 0, c3_tls_tbss_size);
    __asm__ volatile("mv tp, %0" :: "r"(block));
    // thread_allocator is itself tlocal — this fresh block's copy of it is
    // whatever the static .tdata image says (unbacked), not the pointer
    // esp32_mem_init() assigned into the boot-time block. Re-point it here.
    esp32_mem_activate();
}

extern int esp_rom_printf(const char *fmt, ...);

__attribute__((constructor(1)))
static void c3_tls_init(void) {
    size_t tdata_size = (size_t)(_thread_local_bss_start - _thread_local_data_start);
    size_t tbss_size = (size_t)(_thread_local_bss_end - _thread_local_bss_start);
    c3_tls_tdata_size = tdata_size;
    c3_tls_tbss_size = tbss_size;
    c3_tls_block_size = tdata_size + tbss_size;
    memcpy(c3_tls_block, _thread_local_data_start, tdata_size);
    memset(c3_tls_block + tdata_size, 0, tbss_size);
    c3_tls_activate();
    // Bring the C3 heap allocator up for the boot context NOW (constructor
    // priority 1, before libmilktea.a's own @init / .c3_dynamic_register
    // constructors run). Those can allocate while registering @dynamic
    // methods; if they run before the allocator's alloc_fn/thread_allocator
    // are assigned, the first allocation faults. esp32_mem_activate() does
    // all of that assignment at runtime (safe under --reloc=none).
    esp32_mem_activate();

    void *tp_readback;
    __asm__ volatile("mv %0, tp" : "=r"(tp_readback));
    esp_rom_printf("c3_tls_init: block=%p tp_after=%p tdata_size=%d tbss_size=%d\n",
                    (void *)c3_tls_block, tp_readback, (int)tdata_size, (int)tbss_size);
}

// Raw, allocation-free byte output straight to the ROM UART driver — used
// by the C3-side panic handler (esp_panic.c3) so panic messages survive
// even when the rest of the runtime (allocators, io::File) may be in a bad
// state at the point of the panic.
void esp32_panic_print(const char *data, int len) {
    for (int i = 0; i < len; i++) esp_rom_printf("%c", data[i]);
}

// Diagnostic: log every raw block request the SimpleHeapAllocator's free
// list makes to our backing bump arena, to tell apart "many small requests
// accumulating" (leak / missing temp-allocator reset) from "one/few large
// requests exceeding the arena" (oversized buffers).
void esp32_alloc_log(int size, int used_before, int cap) {
    esp_rom_printf("alloc_log: size=%d used_before=%d cap=%d\n", size, used_before, cap);
}

// A `while(true){}` written in C3 gets caught by c3c's safe-mode infinite-
// loop instrumentation (which itself panics), so the actual halt after
// printing a panic has to live in C, outside that instrumentation.
void esp32_panic_halt(void) {
    taskDISABLE_INTERRUPTS();
    for (;;) { __asm__ volatile("wfi"); }
}

// ---- synthetic stdin (button/key bytes pushed from Arduino side) ----
#define IN_BUF_SIZE 256
static volatile char in_buf[IN_BUF_SIZE];
static volatile int in_head = 0, in_tail = 0;
static SemaphoreHandle_t in_mu;

void esp_input_push(const char *data, int len) {
    if (!in_mu) in_mu = xSemaphoreCreateMutex();
    xSemaphoreTake(in_mu, portMAX_DELAY);
    for (int i = 0; i < len; i++) {
        int next = (in_head + 1) % IN_BUF_SIZE;
        if (next == in_tail) break; // full, drop
        in_buf[in_head] = data[i];
        in_head = next;
    }
    xSemaphoreGive(in_mu);
}

static int in_pop(char *out, int max) {
    if (!in_mu) in_mu = xSemaphoreCreateMutex();
    xSemaphoreTake(in_mu, portMAX_DELAY);
    int n = 0;
    while (n < max && in_tail != in_head) {
        out[n++] = in_buf[in_tail];
        in_tail = (in_tail + 1) % IN_BUF_SIZE;
    }
    xSemaphoreGive(in_mu);
    return n;
}

// ---- synthetic stdout (rendered ANSI frames, consumed by the display side) ----
#define OUT_BUF_SIZE 8192
static volatile char out_buf[OUT_BUF_SIZE];
static volatile int out_head = 0, out_tail = 0;
static SemaphoreHandle_t out_mu;

static void out_push(const char *data, int len) {
    if (!out_mu) out_mu = xSemaphoreCreateMutex();
    xSemaphoreTake(out_mu, portMAX_DELAY);
    for (int i = 0; i < len; i++) {
        int next = (out_head + 1) % OUT_BUF_SIZE;
        if (next == out_tail) break; // full, drop rest (backpressure not modeled)
        out_buf[out_head] = data[i];
        out_head = next;
    }
    xSemaphoreGive(out_mu);
}

// Drains up to max bytes of rendered output for the display side to consume.
int esp_output_pop(char *out, int max) {
    if (!out_mu) out_mu = xSemaphoreCreateMutex();
    xSemaphoreTake(out_mu, portMAX_DELAY);
    int n = 0;
    while (n < max && out_tail != out_head) {
        out[n++] = out_buf[out_tail];
        out_tail = (out_tail + 1) % OUT_BUF_SIZE;
    }
    xSemaphoreGive(out_mu);
    return n;
}

// ---- fixed terminal geometry (matches the LovyanGFX cell grid) ----
#define ESP_TERM_COLS 53
#define ESP_TERM_ROWS 30

// ---- tty.c3 externs ----

// Named esp32_* rather than the plain POSIX names — ESP-IDF's own
// newlib/VFS already defines real tcgetattr/tcsetattr/raise/read/write/poll
// (wired to actual UART fds), and linking a second definition of the same
// symbol name fails. Our vendored tty.c3/milktea.c3 call these renamed
// versions instead, keeping fd 0/1 as our own synthetic queues rather than
// the real UART.
int esp32_tcgetattr(int fd, char *termios_buf) { (void)fd; (void)termios_buf; return 0; }
int esp32_tcsetattr(int fd, int flags, char *termios_buf) { (void)fd; (void)flags; (void)termios_buf; return 0; }
int esp32_cfmakeraw(char *termios_buf) { (void)termios_buf; return 0; }

typedef struct { int fd; short events; short revents; } shim_pollfd_t;

int esp32_poll(void *fds, unsigned long nfds, int timeout_ms) {
    shim_pollfd_t *pfd = (shim_pollfd_t *)fds;
    if (nfds < 1) return 0;
    if (pfd->fd != 0) return 0;

    TickType_t start = xTaskGetTickCount();
    TickType_t timeout_ticks = pdMS_TO_TICKS(timeout_ms > 0 ? timeout_ms : 0);
    for (;;) {
        if (in_tail != in_head) {
            pfd->revents = 1; // POLLIN
            return 1;
        }
        if (timeout_ms <= 0) return 0;
        if ((xTaskGetTickCount() - start) >= timeout_ticks) return 0;
        vTaskDelay(pdMS_TO_TICKS(5));
    }
}

long esp32_read(int fd, void *buf, long nbytes) {
    if (fd == 0) return in_pop((char *)buf, (int)nbytes);
    return 0;
}

long esp32_write(int fd, void *buf, long nbytes) {
    if (fd == 1) {
        out_push((const char *)buf, (int)nbytes);
        return nbytes;
    }
    return nbytes;
}

int c3_get_winsize(int fd, unsigned short *row, unsigned short *col) {
    (void)fd;
    *row = ESP_TERM_ROWS;
    *col = ESP_TERM_COLS;
    return 0;
}

long long c3_time_ms(void) {
    return (long long)(esp_timer_get_time() / 1000);
}

long c3_time_ms_long(void) {
    return (long)(esp_timer_get_time() / 1000);
}

double c3_sin(double x) { return sin(x); }
double c3_cos(double x) { return cos(x); }

int c3_list_dir(char *path, char *names, int *is_dirs, int max_entries) {
    (void)path; (void)names; (void)is_dirs; (void)max_entries;
    return 0; // no filesystem on this target
}

void *esp32_signal(int signum, void *handler) { (void)signum; (void)handler; return 0; }
int esp32_raise(int signum) { (void)signum; return 0; }
int esp32_kill(int pid, int signum) { (void)pid; (void)signum; return 0; }
int esp32_getpid(void) { return 1; }
char *esp32_getenv(const char *name) { (void)name; return 0; }

// ---- FreeRTOS-backed replacements for std::thread (see esp_sync.c3) ----

void *esp32_mutex_create(void) {
    return xSemaphoreCreateMutex();
}
void esp32_mutex_lock(void *m) {
    xSemaphoreTake((SemaphoreHandle_t)m, portMAX_DELAY);
}
void esp32_mutex_unlock(void *m) {
    xSemaphoreGive((SemaphoreHandle_t)m);
}
void esp32_mutex_destroy(void *m) {
    vSemaphoreDelete((SemaphoreHandle_t)m);
}

void *esp32_cond_create(void) {
    return xSemaphoreCreateBinary();
}
void esp32_cond_signal(void *c) {
    xSemaphoreGive((SemaphoreHandle_t)c);
}
void esp32_cond_broadcast(void *c) {
    // Single-waiter usage in InputQueue (only used to wake the drain loop
    // on close) — giving repeatedly approximates broadcast well enough.
    for (int i = 0; i < 4; i++) xSemaphoreGive((SemaphoreHandle_t)c);
}
int esp32_cond_wait_timeout(void *c, void *m, long timeout_ms) {
    // Standard condvar contract: caller holds m locked; we release it while
    // waiting on c, then reacquire m before returning.
    xSemaphoreGive((SemaphoreHandle_t)m);
    int got = xSemaphoreTake((SemaphoreHandle_t)c, pdMS_TO_TICKS(timeout_ms)) == pdTRUE;
    xSemaphoreTake((SemaphoreHandle_t)m, portMAX_DELAY);
    return got;
}
void esp32_cond_destroy(void *c) {
    vSemaphoreDelete((SemaphoreHandle_t)c);
}

typedef int (*reader_fn_t)(void *);

typedef struct {
    reader_fn_t fn;
    void *arg;
} reader_task_args_t;

static void reader_task_trampoline(void *pv) {
    c3_tls_new(); // fresh task = fresh, private TLS block (not shared with milkteaTask)
    reader_task_args_t *a = (reader_task_args_t *)pv;
    a->fn(a->arg);
    vPortFree(a);
    vTaskDelete(NULL);
}

void esp32_spawn_reader(reader_fn_t fn, void *arg) {
    reader_task_args_t *a = (reader_task_args_t *)pvPortMalloc(sizeof(reader_task_args_t));
    a->fn = fn;
    a->arg = arg;
    xTaskCreate(reader_task_trampoline, "milktea_reader", 4096, a, 1, NULL);
}
