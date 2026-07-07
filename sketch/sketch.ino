/**
 * milktea-on-ESP32 PoC — runs a real milktea TUI program (examples/counter,
 * vendored + patched for this target in src/milktea) natively on the C5
 * CYD, with no host machine involved at all.
 *
 * This first pass proves the whole stack executes on real hardware: the
 * C3-compiled milktea event loop, its FreeRTOS-backed input reader task
 * (replacing std::thread, which has no riscv32 backend), and the ANSI
 * frames it renders. Output is dumped to Serial for now — swapping that
 * for the LovyanGFX Cell-diff renderer from the earlier PoC is the next
 * step, once we've confirmed the framework itself runs correctly.
 */

#include "src/milktea_esp/shim.h"

static void milkteaTask(void *pv) {
    c3_tls_new(); // fresh task = fresh, private TLS block (not shared with the reader task)
    main(); // C3-compiled counter.c3 entry: milktea::@run(&c)
    vTaskDelete(NULL);
}

void setup() {
    Serial.begin(115200);
    delay(500);
    Serial.println("\n--- milktea-on-ESP32 PoC ---");

    BaseType_t ok = xTaskCreate(milkteaTask, "milktea", 65536, NULL, 1, NULL);
    if (ok != pdPASS) {
        Serial.printf("xTaskCreate(milktea) failed: %d (free heap %u)\n", (int)ok, (unsigned)ESP.getFreeHeap());
    }
}

void loop() {
    static char buf[512];
    int n = esp_output_pop(buf, sizeof(buf));
    if (n > 0) {
        Serial.write((const uint8_t *)buf, n);
    }
    delay(20);
}
