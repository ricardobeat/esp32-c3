module milktea;

// Minimal FreeRTOS-backed replacements for std::thread::Mutex /
// ConditionVariable — c3's std::thread has no backend for the
// riscv32/freestanding target, but ESP32-Arduino already runs FreeRTOS, so
// we implement just the handful of operations InputQueue needs directly
// against FreeRTOS semaphores via a small C shim (esp_thread_shim.c).

extern fn void* esp32_mutex_create();
extern fn void esp32_mutex_lock(void* m);
extern fn void esp32_mutex_unlock(void* m);
extern fn void esp32_mutex_destroy(void* m);

extern fn void* esp32_cond_create();
extern fn void esp32_cond_signal(void* c);
extern fn void esp32_cond_broadcast(void* c);
extern fn bool esp32_cond_wait_timeout(void* c, void* m, long timeout_ms);
extern fn void esp32_cond_destroy(void* c);

alias ReaderFn = fn int(void* arg);

extern fn void esp32_spawn_reader(ReaderFn readerFn, void* arg);

struct EspMutex {
	void* handle;
}

fn void? EspMutex.init(EspMutex* self) {
	self.handle = esp32_mutex_create();
}
fn void EspMutex.lock(EspMutex* self) {
	esp32_mutex_lock(self.handle);
}
fn void EspMutex.unlock(EspMutex* self) {
	esp32_mutex_unlock(self.handle);
}
fn void EspMutex.destroy(EspMutex* self) {
	esp32_mutex_destroy(self.handle);
}

struct EspCond {
	void* handle;
}

fn void? EspCond.init(EspCond* self) {
	self.handle = esp32_cond_create();
}
fn void EspCond.signal(EspCond* self) {
	esp32_cond_signal(self.handle);
}
fn void EspCond.broadcast(EspCond* self) {
	esp32_cond_broadcast(self.handle);
}
fn bool EspCond.wait_timeout(EspCond* self, EspMutex* m, long timeout_ms) {
	return esp32_cond_wait_timeout(self.handle, m.handle, timeout_ms);
}
fn void EspCond.destroy(EspCond* self) {
	esp32_cond_destroy(self.handle);
}
