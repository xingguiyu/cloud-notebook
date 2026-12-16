// 共用核心（core/src/ffi.rs）的 C 接口。返回的字符串用完要调 cn_free 还回去。
#include <stddef.h>
#include <stdint.h>

char *cn_call(const char *method, const char *args);
char *cn_save_image(const char *note, const char *ext, const uint8_t *bytes, size_t len);
void cn_free(char *p);
int cn_cli(const char *args, const char *data, const char *version);
char *cn_safe_attach(const uint8_t *bytes, size_t len);
uint8_t *cn_safe_file(const char *id, size_t *len);
void cn_free_bytes(uint8_t *p, size_t len);
