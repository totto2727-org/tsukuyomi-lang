// Freestanding wasm32 command adapter. Canonical ABI result areas are aligned
// for their largest payload. Every returned list belongs to the caller.
typedef unsigned U;
typedef unsigned long long L;
typedef long long I;
typedef unsigned char B;
typedef struct {
  char *p;
  U n;
} S;
typedef struct {
  U tag;
  L value;
} V;
typedef struct {
  I rc;
  U kind, tag, len, cap;
  void *data;
} Obj;
typedef struct {
  U tag;
  union {
    U handle;
    S str;
    struct {
      B code;
      U error;
    } stream;
  };
} Result;

// With wasm32 pointers and little-endian memory the discriminant is the low
// byte of the first word. A stream error carries a second discriminant.
_Static_assert(sizeof(S) == 8 && sizeof(V) == 16, "guest string and value ABI");
_Static_assert(__builtin_offsetof(Obj, data) == 24, "guest array storage");
_Static_assert(__builtin_offsetof(Result, stream.error) == 8,
               "stream error payload");

#define IMPORT(m, n) __attribute__((import_module(m), import_name(n)))
#define WASI(m, n) IMPORT("wasi:" m "@0.2.0", n)
#define EXPORT(n) __attribute__((export_name(#n)))
#define DESC(n) WASI("filesystem/types", "[method]descriptor." n)
#define STREAM(n) WASI("io/streams", "[method]" n)
#define DROP(m, n) WASI(m, "[resource-drop]" n)
IMPORT("env", "allocRaw") void *raw(U, U);
IMPORT("env", "freeRaw") void release(void *);
IMPORT("env", "allocObj") Obj *object(U, U, U, U);
WASI("cli/environment", "get-arguments") void args(S *);
WASI("cli/environment", "get-environment") void environment(S *);
WASI("cli/environment", "initial-cwd") void cwd(Result *);
WASI("cli/stdin", "get-stdin") U input(void);
WASI("cli/stdout", "get-stdout") U output(void);
WASI("cli/stderr", "get-stderr") U errors(void);
WASI("cli/terminal-stdin", "get-terminal-stdin") void term_in(Result *);
WASI("cli/terminal-stdout", "get-terminal-stdout") void term_out(Result *);
WASI("cli/terminal-stderr", "get-terminal-stderr") void term_err(Result *);
DROP("cli/terminal-input", "terminal-input") void drop_ti(U);
DROP("cli/terminal-output", "terminal-output") void drop_to(U);
DROP("io/error", "error") void drop_error(U);
DROP("io/streams", "input-stream") void drop_input(U);
DROP("io/streams", "output-stream") void drop_output(U);
STREAM("input-stream.blocking-read") void read_stream(U, L, Result *);
STREAM("output-stream.blocking-write-and-flush")
void write_stream(U, const char *, U, Result *);
WASI("clocks/monotonic-clock", "now") L now(void);
WASI("clocks/monotonic-clock", "subscribe-duration") U subscribe(L);
WASI("io/poll", "[method]pollable.block") void block(U);
DROP("io/poll", "pollable") void drop_poll(U);
WASI("random/random", "get-random-bytes") void random_bytes(L, S *);
WASI("filesystem/preopens", "get-directories") void preopens(S *);
DESC("open-at") void open_at(U, U, char *, U, U, U, Result *);
DESC("stat-at") void stat_at(U, U, char *, U, void *);
DESC("read-via-stream") void reader(U, L, Result *);
DESC("write-via-stream") void writer(U, L, Result *);
DESC("append-via-stream") void appender(U, Result *);
DESC("read-directory") void directory(U, Result *);
DESC("create-directory-at") void mkdir_at(U, char *, U, Result *);
DESC("remove-directory-at") void rmdir_at(U, char *, U, Result *);
DESC("unlink-file-at") void unlink_at(U, char *, U, Result *);
DESC("rename-at") void rename_at(U, char *, U, U, char *, U, Result *);
DESC("readlink-at") void readlink_at(U, char *, U, Result *);
WASI("filesystem/types", "[method]directory-entry-stream.read-directory-entry")
void next_entry(U, void *);
DROP("filesystem/types", "descriptor") void close_fd(U);
DROP("filesystem/types", "directory-entry-stream") void close_dir(U);

static void dispose(void *p) {
  if (p)
    release(p);
}
static U size(U n, U width, U base) {
  if (n > (0x7fffffff - base) / width)
    __builtin_trap();
  return n * width + base;
}
static void copy(void *to, const void *from, U n) {
  if (n)
    __builtin_memcpy(to, from, n);
}
static int same(const char *a, const char *b, U n) {
  for (U i = 0; i < n; i++)
    if (a[i] != b[i])
      return 0;
  return 1;
}
static V ref(Obj *o) { return (V){3, (U)o}; }
static Obj *string(char *p, U n) {
  Obj *o = object(size(n, 1, 21), 8, 1, 0);
  o->len = n;
  copy((char *)o + 20, p, n);
  return o;
}
static Obj *array(U n, U kind) {
  Obj *o = object(32, 8, kind, 0);
  o->len = o->cap = n;
  o->data = n ? raw(size(n, kind == 19 ? 16 : 1, 0), 8) : 0;
  return o;
}
static Obj *box(U n, U kind, U tag) {
  Obj *o = object(size(n, 16, 24), 8, kind, tag);
  o->len = n;
  return o;
}
static V *fields(Obj *o) {
  return o->kind == 19 ? o->data : (V *)((char *)o + 24);
}
static int error(V *out, char *msg, U len) {
  Obj *o = box(1, 8, 900002);
  fields(o)[0] = ref(string(msg, len));
  *out = ref(o);
  return 1;
}
#define FAIL(out, msg) error(out, msg, sizeof(msg) - 1)
typedef struct {
  char *p;
  U n, cap;
} Buf;
static void append(Buf *b, const char *p, U n) {
  U len = size(n, 1, b->n);
  if (len > b->cap) {
    U cap = len < 1024 ? 1024 : len < 0x40000000 ? len * 2 : len;
    char *q = raw(cap, 8);
    copy(q, b->p, b->n);
    dispose(b->p);
    b->p = q;
    b->cap = cap;
  }
  copy(b->p + b->n, p, n);
  b->n = len;
}
static U exit_code, failed, has_in, stdin_fd;
static L start;
static int write_all(U fd, const char *p, U n) {
  while (n) {
    U k = n > 4096 ? 4096 : n;
    Result r = {0};
    write_stream(fd, p, k, &r);
    if ((B)r.tag) {
      if (!r.stream.code)
        drop_error(r.stream.error);
      return 1;
    }
    p += k;
    n -= k;
  }
  return 0;
}
static void print(U fd, const char *p, U n, int line) {
  failed |= write_all(fd, p, n);
  if (line)
    failed |= write_all(fd, "\n", 1);
  drop_output(fd);
}
EXPORT(io_println) void io_println(char *p, U n) { print(output(), p, n, 1); }
EXPORT(io_print) void io_print(char *p, U n) { print(output(), p, n, 0); }
EXPORT(io_eprintln) void io_eprintln(char *p, U n) { print(errors(), p, n, 1); }
EXPORT(io_write_stdout_bytes) void io_write_stdout_bytes(Obj *o) {
  print(output(), o->data, o->len, 0);
}
EXPORT(io_is_tty) U io_is_tty(I fd) {
  Result r = {0};
  if (fd == 0)
    term_in(&r);
  else if (fd == 1)
    term_out(&r);
  else if (fd == 2)
    term_err(&r);
  if (!(B)r.tag)
    return 0;
  if (fd)
    drop_to(r.handle);
  else
    drop_ti(r.handle);
  return 1;
}
static int read_all(U fd, I count, int line, int bytes, V *out) {
  Buf b = {0};
  int err = 0;
  while (count < 0 || b.n < count) {
    Result r = {0};
    U n = line ? 1 : count < 0 || count - b.n > 65536 ? 65536 : count - b.n;
    read_stream(fd, n, &r);
    if ((B)r.tag) {
      if (!r.stream.code) {
        drop_error(r.stream.error);
        err = 1;
      } else if (count >= 0)
        err = 1;
      break;
    }
    append(&b, r.str.p, r.str.n);
    dispose(r.str.p);
    if (line && b.n && b.p[b.n - 1] == '\n')
      break;
  }
  if (err) {
    dispose(b.p);
    return FAIL(out, "WASI stream read failed or unexpected EOF");
  }
  if (bytes) {
    Obj *o = array(0, 25);
    o->data = b.p;
    o->len = b.n;
    o->cap = b.cap;
    *out = ref(o);
  } else {
    *out = ref(string(b.p, b.n));
    dispose(b.p);
  }
  return 0;
}
static U get_input(void) {
  if (!has_in) {
    stdin_fd = input();
    has_in = 1;
  }
  return stdin_fd;
}
EXPORT(io_read_line) int io_read_line(V *out) {
  return read_all(get_input(), -1, 1, 0, out);
}
EXPORT(io_read_bytes) int io_read_bytes(I n, V *out) {
  if (n > 0x7fffffff)
    return FAIL(out, "read too large");
  return read_all(get_input(), n < 0 ? 0 : n, 0, 0, out);
}
EXPORT(io_read_stdin_bytes) int io_read_stdin_bytes(V *out) {
  return read_all(get_input(), -1, 0, 1, out);
}
EXPORT(clock_now_ms) L clock_now_ms(void) {
  L t = now();
  if (!start)
    start = t;
  return (t - start) / 1000000;
}
EXPORT(clock_sleep_ms) void clock_sleep_ms(U ctx, I ms) {
  if (ms <= 0)
    return;
  if ((L)ms > ~0ULL / 1000000)
    __builtin_trap();
  U p = subscribe(ms * 1000000ULL);
  block(p);
  drop_poll(p);
}
EXPORT(safepoint_yield) void safepoint_yield(U ctx) {}
EXPORT(sys_exit) int sys_exit(I code) {
  exit_code = code;
  return 3;
}
EXPORT(proc_set_exit_code) void proc_set_exit_code(I code) { exit_code = code; }
EXPORT(sys_random_bytes) int sys_random_bytes(I count, V *out) {
  if (count < 0 || count > 16777216)
    return FAIL(out, "randomBytes count out of range");
  S s;
  random_bytes(count, &s);
  Obj *o = array(s.n, 19);
  for (U i = 0; i < s.n; i++)
    fields(o)[i] = (V){1, (B)s.p[i]};
  dispose(s.p);
  *out = ref(o);
  return 0;
}
EXPORT(env_args) Obj *env_args(void) {
  S s;
  args(&s);
  S *a = (S *)s.p;
  Obj *o = box(s.n ? s.n - 1 : 0, 5, 0);
  for (U i = 0; i < s.n; i++) {
    if (i)
      fields(o)[i - 1] = ref(string(a[i].p, a[i].n));
    dispose(a[i].p);
  }
  dispose(a);
  return o;
}
typedef struct {
  S key, value;
} Pair;
static void free_env(S s) {
  Pair *a = (Pair *)s.p;
  for (U i = 0; i < s.n; i++) {
    dispose(a[i].key.p);
    dispose(a[i].value.p);
  }
  dispose(a);
}
EXPORT(env_entries) Obj *env_entries(void) {
  S s;
  environment(&s);
  Pair *a = (Pair *)s.p;
  Obj *o = box(s.n, 5, 0);
  for (U i = 0; i < s.n; i++) {
    Buf b = {0};
    append(&b, a[i].key.p, a[i].key.n);
    append(&b, "=", 1);
    append(&b, a[i].value.p, a[i].value.n);
    fields(o)[i] = ref(string(b.p, b.n));
    dispose(b.p);
  }
  free_env(s);
  return o;
}
EXPORT(env_get_or) void env_get_or(char *p, U n, U tag, L value, V *out) {
  S s;
  environment(&s);
  Pair *a = (Pair *)s.p;
  for (U i = 0; i < s.n; i++)
    if (a[i].key.n == n && same(p, a[i].key.p, n)) {
      *out = ref(string(a[i].value.p, a[i].value.n));
      free_env(s);
      return;
    }
  free_env(s);
  if (tag == 3 && value) {
    Obj *o = (Obj *)(U)value;
    if (o->rc > 0)
      o->rc++;
  }
  *out = (V){tag, value};
}

// Borrow preopens until finish. Reject parent segments before issuing any
// operation, including mutations of intermediate directories.
typedef struct {
  U fd;
  S name;
} Mount;
static Mount *mounts;
static U count, ready;
static Result working;
static void init_fs(void) {
  if (ready)
    return;
  S a;
  preopens(&a);
  mounts = (Mount *)a.p;
  count = a.n;
  cwd(&working);
  ready = 1;
}
static int resolve(char *p, U n, Mount *out) {
  init_fs();
  if (!n)
    return 0;
  for (U i = 0; i < n;) {
    U j = i;
    while (i < n && p[i] != '/') {
      if (!p[i])
        return 0;
      i++;
    }
    if (i - j == 2 && same(p + j, "..", 2))
      return 0;
    i++;
  }
  U best = 0, index = count;
  if (*p == '/') {
    for (U i = 0; i < count; i++) {
      S m = mounts[i].name;
      while (m.n > 1 && m.p[m.n - 1] == '/')
        m.n--;
      if (m.n > best && m.n <= n && same(m.p, p, m.n) &&
          (n == m.n || m.n == 1 || p[m.n] == '/')) {
        index = i;
        best = m.n;
      }
    }
    while (best < n && p[best] == '/')
      best++;
  } else {
    for (U i = 0; i < count; i++) {
      S m = mounts[i].name;
      if ((B)working.tag ? m.n == working.str.n && same(m.p, working.str.p, m.n)
                         : m.n == 1 && *m.p == '.') {
        index = i;
        break;
      }
    }
    if (index == count && count == 1 && !(B)working.tag)
      index = 0;
  }
  if (index == count)
    return 0;
  out->fd = mounts[index].fd;
  out->name = best == n ? (S){".", 1} : (S){p + best, n - best};
  return 1;
}
static int path_error(V *out, char *p, U n) {
  Buf b = {0};
  append(&b, "WASI filesystem: ", 17);
  append(&b, p, n);
  int rc = error(out, b.p, b.n);
  dispose(b.p);
  return rc;
}
static U kind(B t) { return t == 6 ? 1 : t == 3 ? 2 : t == 5 ? 3 : t ? 4 : 0; }
typedef struct {
  L tag, type, links, length, access[3], modified, sec, nsec, change[3];
} Stat;
_Static_assert(sizeof(Stat) == 104 && __builtin_offsetof(Stat, sec) == 64,
               "result<descriptor-stat, error-code>");
static Stat metadata(char *p, U n, int follow) {
  Mount m;
  Stat s = {.tag = 1};
  if (resolve(p, n, &m)) {
    s.tag = 0;
    stat_at(m.fd, follow, m.name.p, m.name.n, &s);
  }
  return s;
}
static Obj *stats(char *p, U n, int follow) {
  Stat s = metadata(p, n, follow);
  Obj *o = array(9, 19);
  L t = s.sec > (0x7fffffffffffffffULL - 999) / 1000
            ? 0x7fffffffffffffffULL
            : s.sec * 1000 + (U)s.nsec / 1000000;
  L values[] = {1, kind(s.type),         s.length, s.length, 0, 0, s.links,
                0, (B)s.modified ? t : 0};
  for (U i = 0; i < 9; i++)
    fields(o)[i] = (V){1, (B)s.tag ? 0 : values[i]};
  return o;
}
EXPORT(fs_lstat) Obj *fs_lstat(char *p, U n) { return stats(p, n, 0); }
EXPORT(fs_stat) Obj *fs_stat(char *p, U n) { return stats(p, n, 1); }
EXPORT(fs_is_dir) int fs_is_dir(char *p, U n) {
  Stat s = metadata(p, n, 1);
  return !(B)s.tag && (B)s.type == 3;
}
EXPORT(fs_exists) int fs_exists(char *p, U n) {
  return !(B)metadata(p, n, 1).tag;
}
static int file_io(char *p, U n, char *data, U len, int mode, V *out) {
  Mount m;
  if (!resolve(p, n, &m))
    return path_error(out, p, n);
  Result r = {0};
  open_at(m.fd, 1, m.name.p, m.name.n,
          mode < 2    ? 0
          : mode == 2 ? 9
                      : 1,
          mode < 2 ? 1 : 2, &r);
  if ((B)r.tag)
    return path_error(out, p, n);
  U fd = r.handle;
  if (mode < 2)
    reader(fd, 0, &r);
  else if (mode == 2)
    writer(fd, 0, &r);
  else
    appender(fd, &r);
  int status = 0;
  if ((B)r.tag)
    status = path_error(out, p, n);
  else if (mode < 2) {
    status = read_all(r.handle, -1, 0, mode, out);
    drop_input(r.handle);
  } else {
    if (write_all(r.handle, data, len))
      status = path_error(out, p, n);
    else
      *out = (V){0};
    drop_output(r.handle);
  }
  close_fd(fd);
  return status;
}
EXPORT(fs_read_file) int fs_read_file(char *p, U n, V *out) {
  return file_io(p, n, 0, 0, 0, out);
}
EXPORT(fs_read_bytes) int fs_read_bytes(char *p, U n, V *out) {
  return file_io(p, n, 0, 0, 1, out);
}
EXPORT(fs_write_file)
int fs_write_file(char *p, U n, char *data, U len, V *out) {
  return file_io(p, n, data, len, 2, out);
}
static int file_write_bool(char *p, U n, char *data, U len, int mode) {
  Mount m;
  if (!resolve(p, n, &m))
    return 0;
  Result r = {0};
  open_at(m.fd, 1, m.name.p, m.name.n, mode == 2 ? 9 : 1, 2, &r);
  if ((B)r.tag)
    return 0;
  U fd = r.handle;
  if (mode == 2)
    writer(fd, 0, &r);
  else
    appender(fd, &r);
  int ok = 0;
  if (!(B)r.tag) {
    ok = !write_all(r.handle, data, len);
    drop_output(r.handle);
  }
  close_fd(fd);
  return ok;
}
EXPORT(fs_write_bytes) int fs_write_bytes(char *p, U n, Obj *o) {
  return o ? file_write_bool(p, n, o->data, o->len, 2) : 0;
}
EXPORT(fs_write_buffer) int fs_write_buffer(char *p, U n, Obj *o, V *out) {
  return file_io(p, n, o->data, o->len, 2, out);
}
EXPORT(fs_append_bytes) int fs_append_bytes(char *p, U n, Obj *o) {
  return o ? file_write_bool(p, n, o->data, o->len, 3) : 0;
}
EXPORT(fs_readlink) int fs_readlink(char *p, U n, V *out) {
  Mount m;
  if (!resolve(p, n, &m))
    return path_error(out, p, n);
  Result r = {0};
  readlink_at(m.fd, m.name.p, m.name.n, &r);
  if ((B)r.tag)
    return path_error(out, p, n);
  *out = ref(string(r.str.p, r.str.n));
  dispose(r.str.p);
  return 0;
}
EXPORT(fs_mkdir_all) int fs_mkdir_all(char *p, U n, V *out) {
  Mount m;
  if (!resolve(p, n, &m))
    return path_error(out, p, n);
  for (U i = 1; i <= m.name.n; i++)
    if ((i == m.name.n || m.name.p[i] == '/') && m.name.p[i - 1] != '/') {
      Result r = {0};
      mkdir_at(m.fd, m.name.p, i, &r);
      if ((B)r.tag) {
        Stat s = {0};
        stat_at(m.fd, 1, m.name.p, i, &s);
        if ((B)s.tag || (B)s.type != 3)
          return path_error(out, p, n);
      }
    }
  *out = (V){0};
  return 0;
}
typedef struct {
  U tag, present, type;
  S name;
} Entry;
_Static_assert(__builtin_offsetof(Entry, name) == 12,
               "result<option<directory-entry>, error-code>");
static int list(char *p, U n, V *out, int typed) {
  Mount m;
  if (!resolve(p, n, &m))
    return path_error(out, p, n);
  Result r = {0};
  open_at(m.fd, 1, m.name.p, m.name.n, 2, 1, &r);
  if ((B)r.tag)
    return path_error(out, p, n);
  U fd = r.handle;
  directory(fd, &r);
  if ((B)r.tag) {
    close_fd(fd);
    return path_error(out, p, n);
  }
  Buf b = {0};
  Entry e = {0};
  for (;;) {
    next_entry(r.handle, &e);
    if ((B)e.tag || !(B)e.present)
      break;
    append(&b, (char *)&e, sizeof e);
  }
  close_dir(r.handle);
  close_fd(fd);
  U len = b.n / sizeof e;
  Obj *o = 0;
  if (!(B)e.tag)
    o = typed ? array(len, 19) : box(len, 5, 0);
  for (U i = 0; i < len; i++) {
    Entry item = ((Entry *)b.p)[i];
    S s = item.name;
    if (o) {
      if (typed) {
        Buf name = {0};
        char t = '0' + kind(item.type);
        append(&name, &t, 1);
        append(&name, s.p, s.n);
        fields(o)[i] = ref(string(name.p, name.n));
        dispose(name.p);
      } else
        fields(o)[i] = ref(string(s.p, s.n));
    }
    dispose(s.p);
  }
  dispose(b.p);
  if (!o)
    return path_error(out, p, n);
  *out = ref(o);
  return 0;
}
EXPORT(fs_list_dir) int fs_list_dir(char *p, U n, V *out) {
  return list(p, n, out, 0);
}
EXPORT(fs_list_dir_types) int fs_list_dir_types(char *p, U n, V *out) {
  return list(p, n, out, 1);
}
static int parent(char *p, U n, Mount *m) {
  if (!resolve(p, n, m))
    return 0;
  S s = m->name;
  U cut = s.n;
  while (cut && s.p[cut - 1] != '/')
    cut--;
  if (cut == s.n || (s.n - cut == 1 && s.p[cut] == '.'))
    return 0;
  Result r = {0};
  open_at(m->fd, 0, cut ? s.p : ".", cut ? cut - 1 : 1, 2, 33, &r);
  if ((B)r.tag)
    return 0;
  *m = (Mount){r.handle, {s.p + cut, s.n - cut}};
  return 1;
}
EXPORT(cache_unlink) int cache_unlink(char *p, U n) {
  Mount m;
  if (!parent(p, n, &m))
    return 1;
  Result r = {0};
  unlink_at(m.fd, m.name.p, m.name.n, &r);
  close_fd(m.fd);
  return (B)r.tag;
}
EXPORT(cache_rename) int cache_rename(char *p, U n, char *q, U k) {
  Mount a, b;
  if (!parent(p, n, &a))
    return 1;
  if (!parent(q, k, &b)) {
    close_fd(a.fd);
    return 1;
  }
  Result r = {0};
  rename_at(a.fd, a.name.p, a.name.n, b.fd, b.name.p, b.name.n, &r);
  close_fd(b.fd);
  close_fd(a.fd);
  return (B)r.tag;
}
static int remove_tree(U parent, S name, U depth) {
  if (depth > 96)
    return 1;
  Stat s = {0};
  stat_at(parent, 0, name.p, name.n, &s);
  if ((B)s.tag)
    return (B)s.type != 20;
  Result r = {0};
  if ((B)s.type != 3) {
    unlink_at(parent, name.p, name.n, &r);
    return (B)r.tag;
  }
  open_at(parent, 0, name.p, name.n, 2, 33, &r);
  if ((B)r.tag)
    return 1;
  U fd = r.handle;
  directory(fd, &r);
  int bad = (B)r.tag;
  if (!bad) {
    Entry e = {0};
    while (!bad) {
      next_entry(r.handle, &e);
      if ((B)e.tag || !(B)e.present)
        break;
      bad = remove_tree(fd, e.name, depth + 1);
      dispose(e.name.p);
    }
    bad |= (B)e.tag;
    close_dir(r.handle);
  }
  close_fd(fd);
  if (bad)
    return 1;
  rmdir_at(parent, name.p, name.n, &r);
  return (B)r.tag;
}
EXPORT(fs_remove_all) int fs_remove_all(char *p, U n, V *out) {
  Mount m;
  if (!parent(p, n, &m))
    return path_error(out, p, n);
  int bad = remove_tree(m.fd, m.name, 0);
  close_fd(m.fd);
  if (bad)
    return path_error(out, p, n);
  *out = (V){0};
  return 0;
}
EXPORT(fs_mkdtemp) int fs_mkdtemp(char *p, U n, V *out) {
  Buf b = {0};
  if (n >= 6 && same(p + n - 6, "XXXXXX", 6))
    n -= 6;
  append(&b, p, n);
  append(&b, "000000000000", 12);
  Mount m;
  if (resolve(b.p, b.n, &m)) {
    for (U i = 0; i < 16; i++) {
      S s;
      random_bytes(6, &s);
      for (U j = 0; j < 12; j++)
        b.p[n + j] = "0123456789abcdef"[(s.p[j / 2] >> (4 * (j % 2))) & 15];
      dispose(s.p);
      Result r = {0};
      mkdir_at(m.fd, m.name.p, m.name.n, &r);
      if (!(B)r.tag) {
        *out = ref(string(b.p, b.n));
        dispose(b.p);
        return 0;
      }
      if (((B *)&r)[1] != 7)
        break;
    }
  }
  dispose(b.p);
  return path_error(out, p, n);
}
EXPORT(finish) int finish(U status, L live) {
  if (has_in) {
    drop_input(stdin_fd);
    has_in = 0;
  }
  if (ready) {
    for (U i = 0; i < count; i++) {
      close_fd(mounts[i].fd);
      dispose(mounts[i].name.p);
    }
    dispose(mounts);
    if ((B)working.tag)
      dispose(working.str.p);
    ready = 0;
  }
  if (live) {
    char msg[64] = "PERCEUS RC LEAK live_allocations=";
    U i = sizeof("PERCEUS RC LEAK live_allocations=") - 1, k = 0;
    char digits[20];
    do {
      digits[k++] = '0' + live % 10;
      live /= 10;
    } while (live);
    while (k)
      msg[i++] = digits[--k];
    io_eprintln(msg, i);
    return 1;
  }
  return failed || exit_code || (status != 0 && status != 3);
}

// No fabricated handles or successful no-op results for unsupported operations.
#define REJECT(name)                                                           \
  do {                                                                         \
    io_eprintln("WASI command unsupported: " #name,                            \
                sizeof("WASI command unsupported: " #name) - 1);               \
    __builtin_trap();                                                          \
  } while (0)
EXPORT(fiber_fork) U fiber_fork(U a0, U a1, U a2, L a3, U a4) {
  REJECT(fiber_fork);
}
EXPORT(fiber_join) U fiber_join(U a0, U a1, L a2, U a3) { REJECT(fiber_join); }
EXPORT(fiber_zip) U fiber_zip(U a0, U a1, U a2, L a3, U a4, L a5, U a6) {
  REJECT(fiber_zip);
}
EXPORT(fiber_all) U fiber_all(U a0, U a1, U a2, L a3, U a4) {
  REJECT(fiber_all);
}
EXPORT(fiber_handle_drop) void fiber_handle_drop(U a0) {
  REJECT(fiber_handle_drop);
}
EXPORT(call_js_closure) U call_js_closure(U a0, U a1, U a2, U a3, U a4, U a5) {
  REJECT(call_js_closure);
}
EXPORT(assert_fail) void assert_fail(U a0, U a1, L a2, U a3, L a4) {
  REJECT(assert_fail);
}
EXPORT(fs_chmod) U fs_chmod(U a0, U a1, L a2, U a3) { REJECT(fs_chmod); }
EXPORT(sys_umask) L sys_umask(void) { REJECT(sys_umask); }
EXPORT(sys_uid) L sys_uid(void) { REJECT(sys_uid); }
EXPORT(proc_run) U proc_run(U a0, U a1, U a2, U a3) { REJECT(proc_run); }
EXPORT(proc_capture) U proc_capture(U a0, U a1, U a2, U a3) {
  REJECT(proc_capture);
}
EXPORT(fiber_race) U fiber_race(U a0, U a1, U a2, L a3, U a4, L a5, U a6) {
  REJECT(fiber_race);
}
EXPORT(clock_timeout) U clock_timeout(U a0, U a1, L a2, U a3, L a4, U a5) {
  REJECT(clock_timeout);
}
EXPORT(sync_handle_drop) void sync_handle_drop(U a0, U a1) {
  REJECT(sync_handle_drop);
}
EXPORT(deferred_make) U deferred_make(void) { REJECT(deferred_make); }
EXPORT(deferred_succeed) U deferred_succeed(U a0, U a1, L a2) {
  REJECT(deferred_succeed);
}
EXPORT(deferred_await) U deferred_await(U a0, U a1, U a2) {
  REJECT(deferred_await);
}
EXPORT(queue_bounded) U queue_bounded(L a0) { REJECT(queue_bounded); }
EXPORT(queue_unbounded) U queue_unbounded(void) { REJECT(queue_unbounded); }
EXPORT(queue_offer) U queue_offer(U a0, U a1, U a2, L a3) {
  REJECT(queue_offer);
}
EXPORT(queue_take) U queue_take(U a0, U a1, U a2) { REJECT(queue_take); }
EXPORT(queue_size) L queue_size(U a0) { REJECT(queue_size); }
EXPORT(semaphore_make) U semaphore_make(L a0) { REJECT(semaphore_make); }
EXPORT(semaphore_acquire) U semaphore_acquire(U a0, U a1, L a2) {
  REJECT(semaphore_acquire);
}
EXPORT(semaphore_release) void semaphore_release(U a0, L a1) {
  REJECT(semaphore_release);
}
// WASI Preview 2 supplies random bytes but no synchronous crypto provider.
EXPORT(crypto_dispatch) Obj *crypto_dispatch(I op, Obj *a, Obj *b, Obj *c, I n) {
  REJECT(crypto_dispatch);
}
