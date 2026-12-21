#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

static int64_t g_tgrep_exit_code = 0;
static int g_tgrep_atexit_registered = 0;

static void tgrep_atexit_handler(void) {
    if (g_tgrep_exit_code != 0) {
        _Exit((int)g_tgrep_exit_code);
    }
}

void tgrep_set_exit_code(int64_t code) {
    g_tgrep_exit_code = code;
    if (!g_tgrep_atexit_registered) {
        g_tgrep_atexit_registered = 1;
        atexit(tgrep_atexit_handler);
    }
}
