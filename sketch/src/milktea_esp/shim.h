#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void esp_input_push(const char *data, int len);
int esp_output_pop(char *out, int max);
void c3_tls_activate(void); // reactivates the boot-time TLS block (rarely needed directly)
void c3_tls_new(void); // allocates+activates a fresh, private TLS block; call once per new task before running C3 code
int main(void); // C3-compiled milktea entry point (counter.c3)
#ifdef __cplusplus
}
#endif
