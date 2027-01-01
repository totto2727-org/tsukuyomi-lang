/* Runtime lookup. A string passed to dlsym is not a linker reference,
 * so an unreferenced grammar object can be dropped. The compiler emits a
 * strong reference only for languages a program actually uses. */

#include <dlfcn.h>

typedef struct TkyTsGrammar TkyTsGrammar;

static TkyTsGrammar *load(const char *symbol) {
    TkyTsGrammar *(*anchor)(void) = (TkyTsGrammar *(*)(void))dlsym(RTLD_DEFAULT, symbol);
    if (anchor == 0) {
        return 0;
    }
    return anchor();
}

TkyTsGrammar *tky_ts_load_bash(void) { return load("tky_ts_anchor_bash"); }
TkyTsGrammar *tky_ts_load_css(void) { return load("tky_ts_anchor_css"); }
TkyTsGrammar *tky_ts_load_html(void) { return load("tky_ts_anchor_html"); }
TkyTsGrammar *tky_ts_load_javascript(void) { return load("tky_ts_anchor_javascript"); }
TkyTsGrammar *tky_ts_load_json(void) { return load("tky_ts_anchor_json"); }
TkyTsGrammar *tky_ts_load_markdown(void) { return load("tky_ts_anchor_markdown"); }
TkyTsGrammar *tky_ts_load_markdown_inline(void) { return load("tky_ts_anchor_markdown_inline"); }
TkyTsGrammar *tky_ts_load_rust(void) { return load("tky_ts_anchor_rust"); }
TkyTsGrammar *tky_ts_load_sql(void) { return load("tky_ts_anchor_sql"); }
TkyTsGrammar *tky_ts_load_toml(void) { return load("tky_ts_anchor_toml"); }
TkyTsGrammar *tky_ts_load_tsx(void) { return load("tky_ts_anchor_tsx"); }
TkyTsGrammar *tky_ts_load_typescript(void) { return load("tky_ts_anchor_typescript"); }
TkyTsGrammar *tky_ts_load_yaml(void) { return load("tky_ts_anchor_yaml"); }
TkyTsGrammar *tky_ts_load_zig(void) { return load("tky_ts_anchor_zig"); }
