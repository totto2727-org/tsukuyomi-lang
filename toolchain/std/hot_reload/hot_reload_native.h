/* Logic-free C ABI declarations for native hot-reload (.dylib/.so) and Web dev HTTP/WS server. */
#ifndef TKY_HOT_RELOAD_NATIVE_H
#define TKY_HOT_RELOAD_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Dynamic guest module boundary (.dylib / .so) */
int64_t tky_hr_dlopen(const char *path);
void tky_hr_dlclose(int64_t handle);
int64_t tky_hr_dlsym_exists(int64_t handle, const char *symbol);
const char *tky_hr_last_error(void);
const char *tky_hr_call0_str(int64_t handle, const char *symbol);
const char *tky_hr_call1_str(int64_t handle, const char *symbol, const char *arg0);
const char *tky_hr_call2_str(int64_t handle, const char *symbol, const char *arg0, const char *arg1);
int64_t tky_hr_live_allocations(void);

/* Built-in loopback HTTP + RFC 6455 WebSocket dev server for `tky app dev --target web` */
int64_t tky_hr_server_start(const char *host, int64_t port, const char *root_dir, const char *hello_json);
int64_t tky_hr_server_port(int64_t handle);
int64_t tky_hr_server_broadcast(int64_t handle, const char *text_json);
int64_t tky_hr_server_ws_count(int64_t handle);
void tky_hr_server_stop(int64_t handle);

#ifdef __cplusplus
}
#endif

#endif /* TKY_HOT_RELOAD_NATIVE_H */
