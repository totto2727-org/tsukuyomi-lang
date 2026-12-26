/* Logic-free C ABI declarations for the freestanding wasm32 command adapter. */
#ifndef TKY_COMMAND_ADAPTER_H
#define TKY_COMMAND_ADAPTER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WasmSlice {
    uint8_t *p;
    uint32_t n;
} WasmSlice;

typedef struct WasmVal {
    uint32_t tag;
    uint64_t value;
} WasmVal;

typedef struct WasmObj {
    int64_t rc;
    uint32_t kind;
    uint32_t tag;
    uint32_t len;
    uint32_t cap;
    void *data;
} WasmObj;

typedef struct WasmStreamErr {
    uint8_t code;
    uint32_t error;
} WasmStreamErr;

typedef struct WasmResult {
    uint32_t tag;
    union {
        uint32_t handle;
        WasmSlice str;
        WasmStreamErr stream;
    };
} WasmResult;

typedef struct WasmPair {
    WasmSlice key;
    WasmSlice value;
} WasmPair;

typedef struct WasmMount {
    uint32_t fd;
    WasmSlice name;
} WasmMount;

typedef struct WasmStat {
    uint64_t tag;
    uint64_t type;
    uint64_t links;
    uint64_t length;
    uint64_t access[3];
    uint64_t modified;
    uint64_t sec;
    uint64_t nsec;
    uint64_t change[3];
} WasmStat;

typedef struct WasmEntry {
    uint32_t tag;
    uint32_t present;
    uint32_t type;
    WasmSlice name;
} WasmEntry;

void io_println(char *p, uint32_t n);
void io_print(char *p, uint32_t n);
void io_eprintln(char *p, uint32_t n);
void io_write_stdout_bytes(WasmObj *o);
uint32_t io_is_tty(int64_t fd);
int32_t io_read_line(WasmVal *out);
int32_t io_read_bytes(int64_t n, WasmVal *out);
int32_t io_read_stdin_bytes(WasmVal *out);
uint64_t clock_now_ms(void);
void clock_sleep_ms(uint32_t ctx, int64_t ms);
void safepoint_yield(uint32_t ctx);
int32_t sys_exit(int64_t code);
void proc_set_exit_code(int64_t code);
int32_t sys_random_bytes(int64_t count, WasmVal *out);
WasmObj *env_args(void);
WasmObj *env_entries(void);
void env_get_or(char *p, uint32_t n, uint32_t tag, uint64_t value, WasmVal *out);
WasmObj *fs_lstat(char *p, uint32_t n);
WasmObj *fs_stat(char *p, uint32_t n);
int32_t fs_is_dir(char *p, uint32_t n);
int32_t fs_exists(char *p, uint32_t n);
int32_t fs_read_file(char *p, uint32_t n, WasmVal *out);
int32_t fs_read_bytes(char *p, uint32_t n, WasmVal *out);
int32_t fs_write_file(char *p, uint32_t n, char *data, uint32_t len, WasmVal *out);
int32_t fs_write_bytes(char *p, uint32_t n, WasmObj *o);
int32_t fs_write_buffer(char *p, uint32_t n, WasmObj *o, WasmVal *out);
int32_t fs_append_bytes(char *p, uint32_t n, WasmObj *o);
int32_t fs_readlink(char *p, uint32_t n, WasmVal *out);
int32_t fs_mkdir_all(char *p, uint32_t n, WasmVal *out);
int32_t fs_list_dir(char *p, uint32_t n, WasmVal *out);
int32_t fs_list_dir_types(char *p, uint32_t n, WasmVal *out);
int32_t cache_unlink(char *p, uint32_t n);
int32_t cache_rename(char *p, uint32_t n, char *q, uint32_t k);
int32_t fs_remove_all(char *p, uint32_t n, WasmVal *out);
int32_t fs_mkdtemp(char *p, uint32_t n, WasmVal *out);
int32_t finish(uint32_t status, uint64_t live);

uint32_t fiber_fork(uint32_t a0, uint32_t a1, uint32_t a2, uint64_t a3, uint32_t a4);
uint32_t fiber_join(uint32_t a0, uint32_t a1, uint64_t a2, uint32_t a3);
uint32_t fiber_zip(uint32_t a0, uint32_t a1, uint32_t a2, uint64_t a3, uint32_t a4, uint64_t a5, uint32_t a6);
uint32_t fiber_all(uint32_t a0, uint32_t a1, uint32_t a2, uint64_t a3, uint32_t a4);
void fiber_handle_drop(uint32_t a0);
uint32_t call_js_closure(uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3, uint32_t a4, uint32_t a5);
void assert_fail(uint32_t a0, uint32_t a1, uint64_t a2, uint32_t a3, uint64_t a4);
uint32_t fs_chmod(uint32_t a0, uint32_t a1, uint64_t a2, uint32_t a3);
uint64_t sys_umask(void);
uint64_t sys_uid(void);
uint32_t proc_run(uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3);
uint32_t proc_capture(uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3);
uint32_t fiber_race(uint32_t a0, uint32_t a1, uint32_t a2, uint64_t a3, uint32_t a4, uint64_t a5, uint32_t a6);
uint32_t clock_timeout(uint32_t a0, uint32_t a1, uint64_t a2, uint32_t a3, uint64_t a4, uint32_t a5);
void sync_handle_drop(uint32_t a0, uint32_t a1);
uint32_t deferred_make(void);
uint32_t deferred_succeed(uint32_t a0, uint32_t a1, uint64_t a2);
uint32_t deferred_await(uint32_t a0, uint32_t a1, uint32_t a2);
uint32_t queue_bounded(uint64_t a0);
uint32_t queue_unbounded(void);
uint32_t queue_offer(uint32_t a0, uint32_t a1, uint32_t a2, uint64_t a3);
uint32_t queue_take(uint32_t a0, uint32_t a1, uint32_t a2);
uint64_t queue_size(uint32_t a0);
uint32_t semaphore_make(uint64_t a0);
uint32_t semaphore_acquire(uint32_t a0, uint32_t a1, uint64_t a2);
void semaphore_release(uint32_t a0, uint64_t a1);
WasmObj *crypto_dispatch(int64_t op, WasmObj *a, WasmObj *b, WasmObj *c, int64_t n);

#ifdef __cplusplus
}
#endif

#endif /* TKY_COMMAND_ADAPTER_H */
