module std::core::mem::allocators @private;

// Installs a default heap Allocator for the freestanding riscv32 target.
// std::core::mem::allocators::thread_allocator defaults to base_allocator(),
// which has no concrete backing on this target (no libc, and no
// freestanding-riscv32 special case exists the way std::core::mem has one
// for FREESTANDING_WASM) — anything that touches the default allocator
// (dstring, @stack_mem, etc.) null-derefs until something assigns a real
// Allocator to it. We back it with a static arena using SimpleHeapAllocator,
// the same mechanism WASM's freestanding backend uses (see
// std::core::mem::initialize_wasm_mem, @if(env::FREESTANDING_WASM)).
//
// Declaring this file as module std::core::mem::allocators @private (an
// exact match, including the @private qualifier) is what grants access to
// thread_allocator, which is itself declared @private in that module —
// C3 resolves @private visibility by matching module declaration, not by
// source file location, so re-opening the module from our own file works.

const sz ESP32_HEAP_SIZE = 160 * mem::KB;
char[ESP32_HEAP_SIZE] esp32_heap_buffer @local;
sz esp32_heap_used @local;

// NOTE: do NOT try to preset alloc_fn via a static initializer
// (`= { .alloc_fn = &esp32_block_alloc }`): this is compiled with
// --reloc=none, so the function-pointer relocation in .data never gets
// fixed up and alloc_fn ends up pointing at garbage (calling it returns a
// bogus block pointer -> load-access fault deep in simple_alloc_alloc).
// alloc_fn must be assigned at RUNTIME (a store the code materializes), done
// in esp32_mem_activate(), which the C-side constructor invokes for the boot
// context before any allocating C3 @init/dynamic-register ctor runs.
SimpleHeapAllocator esp32_heap_allocator @local;

extern fn void esp32_alloc_log(int size, int used_before, int cap);
extern fn void esp32_dbg2(char* tag, iptr a, iptr b);

fn char[]? esp32_block_alloc(sz size) @local
{
	sz aligned = mem::aligned_offset(size, mem::DEFAULT_MEM_ALIGNMENT);
	esp32_alloc_log((int)aligned, (int)esp32_heap_used, (int)ESP32_HEAP_SIZE);
	if (esp32_heap_used + aligned > ESP32_HEAP_SIZE) return mem::OUT_OF_MEMORY~;
	char[] block = esp32_heap_buffer[esp32_heap_used:aligned];
	esp32_heap_used += aligned;
	return block;
}

fn void esp32_mem_init() @init(1) @private
{
	esp32_heap_allocator.init(&esp32_block_alloc);
	thread_allocator = &esp32_heap_allocator;
	// temp_base_allocator (private/allocators_temp.c3) is the allocator the
	// temp-allocator system uses to grow ITS OWN backing arena. Unlike
	// thread_allocator it is a plain, non-tlocal global initialized once at
	// load to base_allocator() = NULL_ALLOCATOR on nolibc — every task's
	// temp-allocator creation fails against it regardless of what we do to
	// thread_allocator per-task. It's not tlocal, so fixing it here, once,
	// at boot covers every task.
	temp_base_allocator = &esp32_heap_allocator;
}

// thread_allocator is tlocal, and each FreeRTOS task now gets its own
// private TLS block (see c3_tls_new() in shim.c) copied fresh from the
// static .tdata init image at task-creation time — it does NOT inherit the
// runtime mutation esp32_mem_init() made to the one-off boot-time TLS
// block. So every new task must re-point its own thread_allocator at the
// (shared, non-tlocal) esp32_heap_allocator instance before running any
// code that allocates.
fn void esp32_mem_activate() @export("esp32_mem_activate")
{
	// Idempotently (re)initialize the shared, non-tlocal heap allocator at
	// runtime — safe under --reloc=none (a static-initializer form is NOT,
	// see the esp32_heap_allocator declaration). Called both from the C-side
	// boot constructor and from every task's c3_tls_new(), before any C3
	// allocation on that context.
	esp32_dbg2("activate &heap/alloc_fn", (iptr)&esp32_heap_allocator, (iptr)(void*)esp32_heap_allocator.alloc_fn);
	if (esp32_heap_allocator.alloc_fn == null) {
		esp32_heap_allocator.alloc_fn = &esp32_block_alloc;
		esp32_heap_allocator.free_list = null;
	}
	temp_base_allocator = &esp32_heap_allocator;
	thread_allocator = &esp32_heap_allocator;
	esp32_dbg2("activate done &ta/alloc_fn", (iptr)&thread_allocator, (iptr)(void*)esp32_heap_allocator.alloc_fn);
	// auto_create_temp is also tlocal, and defaults to false in every
	// task's fresh TLS block (the boot-time-only allow_implicit_temp_
	// allocator_on_load_thread() @init constructor set it true just for
	// the boot context) — without this, any code that reaches for the
	// temp allocator (string::tformat, DString.tinit, @pool, etc.) panics
	// with "Use '@pool_init()' to enable the temp allocator on a new
	// thread." Setting it true here lets each task lazily create its own
	// temp allocator on first use, same as the main thread does.
	auto_create_temp = true;
}
