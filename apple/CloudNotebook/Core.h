// 共用核心（core/src/ffi.rs）的 C 接口。返回的字符串用完要调 cn_free 还回去。
#include <stddef.h>
#include <stdint.h>

char *cn_call(const char *method, const char *args);
char *cn_save_image(const char *note, const char *ext, const uint8_t *bytes, size_t len);
void cn_free(char *p);
