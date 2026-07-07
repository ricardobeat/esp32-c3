/**
 * milktea-on-ESP32 PoC — runs a real milktea TUI program (examples/counter,
 * vendored + patched for this target in src/milktea) natively on the C5
 * CYD, with no host machine involved at all, and paints its frames onto the
 * ST7789 TFT via LovyanGFX.
 *
 * The whole TUI (event loop, xray differential renderer, glaze styling) runs
 * as C3-compiled RISC-V code in a FreeRTOS task. This .ino owns only the
 * display driver: each loop it pulls the live frame's cells out of milktea's
 * xray ScreenBuffer over a tiny C ABI (esp32_cell_* in src/milktea/
 * esp_display.c3) and draws the changed ones — the same cell-diff approach
 * as the standalone matrix-rain PoC, but against milktea's own buffer.
 */

#define LGFX_USE_V1
#include <LovyanGFX.hpp>
#include "src/milktea_esp/shim.h"

// ---- C ABI exported from the C3 side (src/milktea/esp_display.c3) ----
extern "C" {
    int      esp32_cell_cols(void);
    int      esp32_cell_rows(void);
    uint64_t esp32_cell_packed(int col, int row);
}

// ---- ST7789 CYD-C5 panel (pins verified on this board) ----
class LGFX_CYD_C5 : public lgfx::LGFX_Device {
    lgfx::Panel_ST7789 _panel;
    lgfx::Bus_SPI      _bus;
    lgfx::Light_PWM    _light;
public:
    LGFX_CYD_C5() {
        {
            auto cfg = _bus.config();
            cfg.spi_host = SPI2_HOST;
            cfg.spi_mode = 0;
            cfg.freq_write = 40000000;
            cfg.freq_read  = 16000000;
            cfg.spi_3wire  = false;
            cfg.use_lock   = true;
            cfg.dma_channel = SPI_DMA_CH_AUTO;
            cfg.pin_sclk = 6;
            cfg.pin_mosi = 7;
            cfg.pin_miso = 2;
            cfg.pin_dc   = 24;
            _bus.config(cfg);
            _panel.setBus(&_bus);
        }
        {
            auto cfg = _panel.config();
            cfg.pin_cs   = 23;
            cfg.pin_rst  = -1;
            cfg.pin_busy = -1;
            cfg.memory_width  = 240;
            cfg.memory_height = 320;
            cfg.panel_width   = 240;
            cfg.panel_height  = 320;
            cfg.offset_rotation = 0;
            cfg.readable   = false;
            cfg.invert     = false;
            cfg.rgb_order  = true;   // panel is wired BGR
            cfg.dlen_16bit = false;
            cfg.bus_shared = true;
            _panel.config(cfg);
        }
        {
            auto cfg = _light.config();
            cfg.pin_bl = 25;
            cfg.freq   = 44100;
            cfg.pwm_channel = 7;
            _light.config(cfg);
            _panel.setLight(&_light);
        }
        setPanel(&_panel);
    }
};

static LGFX_CYD_C5 display;

// 6x8 built-in font -> 320/6=53 cols, 240/8=30 rows (matches the shim's
// ESP_TERM_COLS/ROWS the C3 side renders into).
static const int MAXCOLS = 53;
static const int MAXROWS = 30;
static const int CELL_W  = 6;
static const int CELL_H  = 8;
static const uint64_t UNSET = 0xFFFFFFFFFFFFFFFFull;

static uint64_t prevPacked[MAXROWS][MAXCOLS];

static void milkteaTask(void *pv) {
    c3_tls_new();
    main(); // milktea::@run(&c)
    vTaskDelete(NULL);
}

void setup() {
    Serial.begin(115200);
    delay(300);
    Serial.println("\n--- milktea-on-ESP32 (LovyanGFX) ---");

    display.init();
    display.setRotation(1);          // 320x240 landscape
    display.setBrightness(180);
    display.fillScreen(TFT_BLACK);
    display.setTextSize(1);
    display.setTextWrap(false);

    for (int r = 0; r < MAXROWS; r++)
        for (int c = 0; c < MAXCOLS; c++)
            prevPacked[r][c] = UNSET;

    BaseType_t ok = xTaskCreate(milkteaTask, "milktea", 65536, NULL, 1, NULL);
    if (ok != pdPASS) {
        Serial.printf("xTaskCreate(milktea) failed: %d (free heap %u)\n",
                      (int)ok, (unsigned)ESP.getFreeHeap());
    }
}

void loop() {
    int cols = esp32_cell_cols();
    int rows = esp32_cell_rows();
    if (cols <= 0 || rows <= 0) { delay(20); return; } // frame not ready yet
    if (cols > MAXCOLS) cols = MAXCOLS;
    if (rows > MAXROWS) rows = MAXROWS;

    display.startWrite();
    for (int row = 0; row < rows; row++) {
        for (int col = 0; col < cols; col++) {
            uint64_t packed = esp32_cell_packed(col, row);
            if (packed == prevPacked[row][col]) continue; // unchanged cell
            prevPacked[row][col] = packed;

            uint32_t cp = (uint32_t)(packed & 0x1FFFFF);
            uint16_t fg = (uint16_t)((packed >> 21) & 0xFFFF);
            uint16_t bg = (uint16_t)((packed >> 37) & 0xFFFF);

            int x = col * CELL_W;
            int y = row * CELL_H;

            display.fillRect(x, y, CELL_W, CELL_H, bg);
            // Built-in font is ASCII only; draw printable ASCII, leave the
            // rest (box-drawing, arrows) as background for now.
            if (cp >= 33 && cp < 127) {
                display.setTextColor(fg, bg);
                display.drawChar((char)cp, x, y);
            }
        }
    }
    display.endWrite();

    delay(16);
}
