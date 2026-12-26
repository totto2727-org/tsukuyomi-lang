/* Logic-free C ABI declarations for the sandbox guest driver sys boundary. */
#ifndef TKY_GUEST_SYS_H
#define TKY_GUEST_SYS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GUEST_MAX_JSON_DEPTH 32
#define GUEST_MAX_LINE_BYTES (64U * 1024U * 1024U)

typedef struct GuestTermios {
    uint64_t iflag;
    uint64_t oflag;
    uint64_t cflag;
    uint64_t lflag;
    uint64_t ispeed;
    uint64_t ospeed;
    uint8_t cc[32];
} GuestTermios;

const char *tky_guest_self_exe(void);
const char *tky_guest_lstat_entry(const char *path);
const char *tky_guest_pty_start(const char *req_json);
const char *tky_guest_pty_serve(const char *req_json);
const char *tky_guest_pty_request(const char *req_json);
void tky_guest_exit(int64_t code);

#ifdef __cplusplus
}
#endif

#endif /* TKY_GUEST_SYS_H */
