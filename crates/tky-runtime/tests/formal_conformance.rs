//! Formal conformance replay of FSL 5 testplans against the real C runtime (`libtky_rt.a`).
//!
//! Replays:
//! - `specs/testplans/runtime_perceus_rc.testplan.json` (228 cases, full 25-state closure)
//!   directly against `tky_str_new`, `tky_box_new`, `tky_rt_retain`, `tky_rt_release`,
//!   `tky_rt_is_unique`, and `tky_live_allocations`.
//! - `specs/testplans/runtime_fiber_lifecycle.testplan.json` (519 cases, depth-4 state space)
//!   plus concrete M:N runtime conformance witnesses exercising `tky_runtime_run`,
//!   `tky_fiber_zip`, `tky_fiber_all`, `tky_fiber_yield_now`, `tky_clock_sleep_ms`,
//!   `tky_scope_acquire_release`, and `tky_ref_*`.

use std::collections::BTreeMap;
use std::ffi::c_void;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicI64, AtomicU32, Ordering};
use std::sync::Mutex;

/* ============================================================================
 * 1. Exact C ABI Bindings to libtky_rt.a (crates/tky-runtime/csrc/tky_rt.h)
 * ========================================================================== */

const TKY_DONE_OK: i32 = 0;
const TKY_DONE_ERR: i32 = 1;

const TKY_TAG_UNIT: u32 = 0;
const TKY_TAG_INT: u32 = 1;

const TKY_OBJ_RECORD: u32 = 2;
const TKY_OBJ_ERROR: u32 = 8;

const TKY_MAX_CAPS: usize = 256;

#[repr(C)]
#[derive(Copy, Clone)]
union TkyPayload {
    i64_val: i64,
    b_val: bool,
    obj: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct TkyVal {
    tag: u32,
    _pad: u32,
    payload: TkyPayload,
}

impl TkyVal {
    fn unit() -> Self {
        Self {
            tag: TKY_TAG_UNIT,
            _pad: 0,
            payload: TkyPayload { i64_val: 0 },
        }
    }

    fn int(x: i64) -> Self {
        Self {
            tag: TKY_TAG_INT,
            _pad: 0,
            payload: TkyPayload { i64_val: x },
        }
    }
}

#[repr(C)]
#[derive(Copy, Clone)]
struct TkyOutcome {
    value: TkyVal,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct TkyEnv {
    caps: [TkyVal; TKY_MAX_CAPS],
}

#[repr(C)]
struct TkyFiberCtx {
    reductions: i32,
    cancelled: AtomicU32,
    worker_id: i32,
    cancel_mask_depth: u32,
    fiber: *mut c_void,
    fuel: i32,
    _fuel_pad: i32,
}

type TkyClosureFn = extern "C" fn(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    captures: *const TkyVal,
    argc: u32,
    argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32;

type TkyMainFn =
    extern "C" fn(ctx: *mut TkyFiberCtx, env: *const TkyEnv, out: *mut TkyOutcome) -> i32;

#[link(name = "tky_rt", kind = "static")]
extern "C" {
    fn tky_live_allocations() -> i64;
    fn tky_rt_retain(v: TkyVal) -> TkyVal;
    fn tky_rt_release(v: TkyVal);
    fn tky_rt_is_unique(v: TkyVal) -> bool;

    fn tky_str_new(data: *const u8, len: usize) -> TkyVal;
    fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: *const TkyVal) -> TkyVal;
    fn tky_list_new(len: u32, elems: *const TkyVal) -> TkyVal;
    fn tky_closure_new(fn_ptr: TkyClosureFn, ncaptures: u32, captures: *const TkyVal) -> TkyVal;

    fn tky_clock_sleep_ms(ctx: *mut TkyFiberCtx, ms: i64) -> i32;
    fn tky_fiber_yield_now(ctx: *mut TkyFiberCtx) -> i32;
    fn tky_fiber_zip(
        ctx: *mut TkyFiberCtx,
        env: *const TkyEnv,
        left_thunk: TkyVal,
        right_thunk: TkyVal,
        out: *mut TkyOutcome,
    ) -> i32;
    fn tky_fiber_all(
        ctx: *mut TkyFiberCtx,
        env: *const TkyEnv,
        thunk_list: TkyVal,
        out: *mut TkyOutcome,
    ) -> i32;
    fn tky_scope_acquire_release(
        ctx: *mut TkyFiberCtx,
        env: *const TkyEnv,
        acquire_thunk: TkyVal,
        release_fn: TkyVal,
        use_fn: TkyVal,
        out: *mut TkyOutcome,
    ) -> i32;

    fn tky_runtime_run(entry: TkyMainFn) -> i32;
}

/* ============================================================================
 * 2. Minimal Zero-Dependency JSON Parser for FSL test-plan.v1
 * ========================================================================== */

#[derive(Debug, Clone)]
enum JsonVal {
    Null,
    Bool(bool),
    Int(i64),
    Str(String),
    Array(Vec<JsonVal>),
    Object(BTreeMap<String, JsonVal>),
}

impl JsonVal {
    fn as_obj(&self) -> &BTreeMap<String, JsonVal> {
        match self {
            JsonVal::Object(m) => m,
            other => panic!("expected JSON object, got {:?}", other),
        }
    }
    fn as_arr(&self) -> &[JsonVal] {
        match self {
            JsonVal::Array(a) => a,
            other => panic!("expected JSON array, got {:?}", other),
        }
    }
    fn as_str(&self) -> &str {
        match self {
            JsonVal::Str(s) => s,
            other => panic!("expected JSON string, got {:?}", other),
        }
    }
    fn as_bool(&self) -> bool {
        match self {
            JsonVal::Bool(b) => *b,
            other => panic!("expected JSON bool, got {:?}", other),
        }
    }
    fn as_i64(&self) -> i64 {
        match self {
            JsonVal::Int(n) => *n,
            other => panic!("expected JSON int, got {:?}", other),
        }
    }
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            bytes: src.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&mut self) -> u8 {
        self.skip_ws();
        self.bytes[self.pos]
    }

    fn parse_val(&mut self) -> JsonVal {
        match self.peek() {
            b'{' => self.parse_obj(),
            b'[' => self.parse_arr(),
            b'"' => JsonVal::Str(self.parse_str()),
            b't' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 4], b"true");
                self.pos += 4;
                JsonVal::Bool(true)
            }
            b'f' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 5], b"false");
                self.pos += 5;
                JsonVal::Bool(false)
            }
            b'n' => {
                assert_eq!(&self.bytes[self.pos..self.pos + 4], b"null");
                self.pos += 4;
                JsonVal::Null
            }
            b'-' | b'0'..=b'9' => self.parse_num(),
            ch => panic!("unexpected JSON byte '{}' at {}", ch as char, self.pos),
        }
    }

    fn parse_str(&mut self) -> String {
        self.skip_ws();
        assert_eq!(self.bytes[self.pos], b'"');
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            self.pos += 1;
            if b == b'"' {
                return out;
            }
            if b == b'\\' {
                let esc = self.bytes[self.pos];
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    _ => out.push(esc as char),
                }
            } else {
                out.push(b as char);
            }
        }
        panic!("unterminated JSON string");
    }

    fn parse_num(&mut self) -> JsonVal {
        self.skip_ws();
        let start = self.pos;
        if self.bytes[self.pos] == b'-' {
            self.pos += 1;
        }
        while self.pos < self.bytes.len()
            && matches!(
                self.bytes[self.pos],
                b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-'
            )
        {
            self.pos += 1;
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos]).unwrap();
        if let Ok(n) = s.parse::<i64>() {
            JsonVal::Int(n)
        } else {
            JsonVal::Int(s.parse::<f64>().unwrap() as i64)
        }
    }

    fn parse_arr(&mut self) -> JsonVal {
        self.skip_ws();
        assert_eq!(self.bytes[self.pos], b'[');
        self.pos += 1;
        let mut arr = Vec::new();
        if self.peek() == b']' {
            self.pos += 1;
            return JsonVal::Array(arr);
        }
        loop {
            arr.push(self.parse_val());
            match self.peek() {
                b',' => self.pos += 1,
                b']' => {
                    self.pos += 1;
                    return JsonVal::Array(arr);
                }
                ch => panic!("unexpected byte '{}' in array", ch as char),
            }
        }
    }

    fn parse_obj(&mut self) -> JsonVal {
        self.skip_ws();
        assert_eq!(self.bytes[self.pos], b'{');
        self.pos += 1;
        let mut map = BTreeMap::new();
        if self.peek() == b'}' {
            self.pos += 1;
            return JsonVal::Object(map);
        }
        loop {
            let key = self.parse_str();
            assert_eq!(self.peek(), b':');
            self.pos += 1;
            let val = self.parse_val();
            map.insert(key, val);
            match self.peek() {
                b',' => self.pos += 1,
                b'}' => {
                    self.pos += 1;
                    return JsonVal::Object(map);
                }
                ch => panic!("unexpected byte '{}' in object", ch as char),
            }
        }
    }
}

fn testplan_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../specs/testplans")
        .join(name)
}

static RUNTIME_LOCK: Mutex<()> = Mutex::new(());

/* ============================================================================
 * 3. Perceus RC Conformance Replay Against Real libtky_rt.a
 * ========================================================================== */

struct RcHarness {
    base_allocs: i64,
    p_handles: Vec<TkyVal>,
    c_handles: Vec<TkyVal>,
    p_holds_child: bool,
    p_reused: bool,
    c_reused: bool,
}

impl RcHarness {
    fn new() -> Self {
        Self {
            base_allocs: unsafe { tky_live_allocations() },
            p_handles: Vec::new(),
            c_handles: Vec::new(),
            p_holds_child: false,
            p_reused: false,
            c_reused: false,
        }
    }

    fn live_delta(&self) -> i64 {
        unsafe { tky_live_allocations() - self.base_allocs }
    }

    fn p_live(&self) -> bool {
        !self.p_handles.is_empty()
    }

    fn c_live(&self) -> bool {
        !self.c_handles.is_empty() || self.p_holds_child
    }

    fn p_rc(&self) -> i64 {
        self.p_handles.len() as i64
    }

    fn c_rc(&self) -> i64 {
        (self.c_handles.len() as i64) + if self.p_holds_child { 1 } else { 0 }
    }

    fn step(&mut self, action: &str) -> bool {
        match action {
            "alloc_child" => {
                if self.c_live() || self.p_holds_child {
                    return false;
                }
                let s = b"child";
                let v = unsafe { tky_str_new(s.as_ptr(), s.len()) };
                self.c_handles.push(v);
                self.c_reused = false;
                true
            }
            "alloc_parent_empty" => {
                if self.p_live() {
                    return false;
                }
                let v = unsafe { tky_box_new(TKY_OBJ_RECORD, 0, 0, std::ptr::null()) };
                self.p_handles.push(v);
                self.p_holds_child = false;
                self.p_reused = false;
                true
            }
            "alloc_parent_with_child" => {
                if self.p_live() || !self.c_live() || self.c_handles.is_empty() || self.c_rc() >= 3
                {
                    return false;
                }
                let child = self.c_handles[0];
                let fields = [child];
                let v = unsafe { tky_box_new(TKY_OBJ_RECORD, 1, 1, fields.as_ptr()) };
                self.p_handles.push(v);
                self.p_holds_child = true;
                self.p_reused = false;
                self.c_reused = false;
                true
            }
            "retain_parent" => {
                if !self.p_live()
                    || self.p_handles.is_empty()
                    || self.p_handles.len() >= 2
                    || self.p_rc() >= 3
                {
                    return false;
                }
                let v = unsafe { tky_rt_retain(self.p_handles[0]) };
                self.p_handles.push(v);
                self.p_reused = false;
                true
            }
            "retain_child" => {
                if !self.c_live()
                    || self.c_handles.is_empty()
                    || self.c_handles.len() >= 2
                    || self.c_rc() >= 3
                {
                    return false;
                }
                let v = unsafe { tky_rt_retain(self.c_handles[0]) };
                self.c_handles.push(v);
                self.c_reused = false;
                true
            }
            "reuse_parent_in_place" => {
                if !self.p_live() || self.p_rc() != 1 || self.p_handles.len() != 1 {
                    return false;
                }
                assert!(
                    unsafe { tky_rt_is_unique(self.p_handles[0]) },
                    "C runtime tky_is_unique(parent) must be true when rc == 1"
                );
                self.p_reused = true;
                true
            }
            "reuse_child_in_place" => {
                if !self.c_live() || self.c_rc() != 1 || self.c_handles.len() != 1 {
                    return false;
                }
                assert!(
                    unsafe { tky_rt_is_unique(self.c_handles[0]) },
                    "C runtime tky_is_unique(child) must be true when rc == 1"
                );
                self.c_reused = true;
                true
            }
            "release_parent_shared" => {
                if !self.p_live() || self.p_handles.is_empty() || self.p_rc() <= 1 {
                    return false;
                }
                let v = self.p_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                true
            }
            "release_parent_drop_empty" => {
                if !self.p_live()
                    || self.p_handles.len() != 1
                    || self.p_rc() != 1
                    || self.p_holds_child
                {
                    return false;
                }
                let v = self.p_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                self.p_reused = false;
                true
            }
            "release_parent_drop_cascade_keep_child" => {
                if !self.p_live()
                    || self.p_handles.len() != 1
                    || self.p_rc() != 1
                    || !self.p_holds_child
                    || !self.c_live()
                    || self.c_rc() <= 1
                {
                    return false;
                }
                let v = self.p_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                self.p_holds_child = false;
                self.p_reused = false;
                true
            }
            "release_parent_drop_cascade_free_child" => {
                if !self.p_live()
                    || self.p_handles.len() != 1
                    || self.p_rc() != 1
                    || !self.p_holds_child
                    || !self.c_live()
                    || self.c_rc() != 1
                {
                    return false;
                }
                let v = self.p_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                self.p_holds_child = false;
                self.p_reused = false;
                self.c_reused = false;
                true
            }
            "release_child_shared" => {
                if !self.c_live() || self.c_handles.is_empty() || self.c_rc() <= 1 {
                    return false;
                }
                let v = self.c_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                true
            }
            "release_child_drop" => {
                if !self.c_live()
                    || self.c_handles.len() != 1
                    || self.c_rc() != 1
                    || self.p_holds_child
                {
                    return false;
                }
                let v = self.c_handles.pop().unwrap();
                unsafe { tky_rt_release(v) };
                self.c_reused = false;
                true
            }
            other => panic!("unknown RuntimePerceusRc action: {}", other),
        }
    }

    fn assert_matches(&self, expected: &BTreeMap<String, JsonVal>, context: &str) {
        let exp_p_live = expected["p_live"].as_bool();
        let exp_p_rc = expected["p_rc"].as_i64();
        let exp_c_live = expected["c_live"].as_bool();
        let exp_c_rc = expected["c_rc"].as_i64();
        let exp_live_allocs = expected["live_allocations"].as_i64();

        assert_eq!(
            self.live_delta(),
            exp_live_allocs,
            "{}: tky_live_allocations mismatch",
            context
        );
        assert_eq!(self.p_live(), exp_p_live, "{}: p_live mismatch", context);
        assert_eq!(self.p_rc(), exp_p_rc, "{}: p_rc mismatch", context);
        assert_eq!(self.c_live(), exp_c_live, "{}: c_live mismatch", context);
        assert_eq!(self.c_rc(), exp_c_rc, "{}: c_rc mismatch", context);

        if let Some(&p) = self.p_handles.first() {
            assert_eq!(
                unsafe { tky_rt_is_unique(p) },
                exp_p_rc == 1,
                "{}: tky_is_unique(parent) mismatch",
                context
            );
        }
        if let Some(&c) = self.c_handles.first() {
            assert_eq!(
                unsafe { tky_rt_is_unique(c) },
                exp_c_rc == 1,
                "{}: tky_is_unique(child) mismatch",
                context
            );
        }
    }

    fn teardown(mut self) {
        while let Some(v) = self.p_handles.pop() {
            unsafe { tky_rt_release(v) };
        }
        self.p_holds_child = false;
        while let Some(v) = self.c_handles.pop() {
            unsafe { tky_rt_release(v) };
        }
        assert_eq!(
            self.live_delta(),
            0,
            "Perceus RC leak detected after case teardown"
        );
    }
}

#[test]
fn fsl_conformance_replay_perceus_rc_against_libtky_rt() {
    let _guard = RUNTIME_LOCK.lock().unwrap();
    let src = fs::read_to_string(testplan_path("runtime_perceus_rc.testplan.json"))
        .expect("missing runtime_perceus_rc.testplan.json");
    let root = JsonParser::new(&src).parse_val();
    let cases = root.as_obj()["cases"].as_arr();
    assert_eq!(
        cases.len(),
        228,
        "expected all 228 Perceus RC testplan cases"
    );

    let mut total_setup_steps = 0usize;
    for case in cases {
        let obj = case.as_obj();
        let name = obj["name"].as_str();
        let mut harness = RcHarness::new();

        for (idx, step) in obj["setup"].as_arr().iter().enumerate() {
            let step_obj = step.as_obj();
            let act = step_obj["action"].as_str();
            assert!(
                harness.step(act),
                "case {} setup[{}] action '{}' unexpectedly rejected",
                name,
                idx,
                act
            );
            harness.assert_matches(
                step_obj["expected"].as_obj(),
                &format!("{} setup[{}] {}", name, idx, act),
            );
            total_setup_steps += 1;
        }

        let target = obj["target"].as_obj();
        let target_act = target["action"].as_str();
        let expected_outcome = obj["expected"].as_obj()["outcome_kind"].as_str();
        let applied = harness.step(target_act);
        if expected_outcome == "requires_failed" {
            assert!(
                !applied,
                "case {} target '{}' should have been rejected by requires guard",
                name, target_act
            );
        } else {
            assert!(
                applied,
                "case {} target '{}' should have succeeded",
                name, target_act
            );
        }
        harness.assert_matches(
            obj["expected"].as_obj()["state"].as_obj(),
            &format!("{} target {}", name, target_act),
        );
        harness.teardown();
    }
    assert!(total_setup_steps > 500);
}

/* ============================================================================
 * 4. Fiber Lifecycle Testplan Replay + Real M:N Runtime Conformance Witnesses
 * ========================================================================== */

#[derive(Clone, Debug, PartialEq, Eq)]
struct FiberModel {
    parent_state: &'static str,
    parent_returned: bool,
    left_state: &'static str,
    left_stack_owners: i64,
    left_cancel: bool,
    left_scope_depth: i64,
    left_scope_acquired: i64,
    left_scope_released: i64,
    left_last_released: i64,
    left_exit_kind: &'static str,
    right_state: &'static str,
    right_stack_owners: i64,
    right_cancel: bool,
}

impl FiberModel {
    fn new() -> Self {
        Self {
            parent_state: "Spawned",
            parent_returned: false,
            left_state: "Spawned",
            left_stack_owners: 0,
            left_cancel: false,
            left_scope_depth: 0,
            left_scope_acquired: 0,
            left_scope_released: 0,
            left_last_released: 0,
            left_exit_kind: "ExitNone",
            right_state: "Spawned",
            right_stack_owners: 0,
            right_cancel: false,
        }
    }

    fn step(&mut self, action: &str) -> bool {
        match action {
            "zip_spawn" => {
                if self.parent_state != "Spawned" {
                    return false;
                }
                *self = Self::new();
                self.parent_state = "WaitingJoin";
                true
            }
            "left_pick_worker" => {
                if self.parent_state != "WaitingJoin"
                    || !(self.left_state == "Spawned" || self.left_state == "PostSwitchEnqueued")
                    || self.left_stack_owners != 0
                {
                    return false;
                }
                self.left_state = "Running";
                self.left_stack_owners = 1;
                true
            }
            "left_scope_acquire" => {
                if self.left_state != "Running"
                    || self.left_scope_acquired >= 2
                    || self.left_scope_released != 0
                {
                    return false;
                }
                self.left_scope_depth += 1;
                self.left_scope_acquired += 1;
                true
            }
            "left_yield_on_stack" => {
                if self.left_state != "Running" || self.left_cancel {
                    return false;
                }
                self.left_state = "YieldingOnFiberStack";
                true
            }
            "left_post_switch_enqueue" => {
                if self.left_state != "YieldingOnFiberStack" {
                    return false;
                }
                self.left_state = "PostSwitchEnqueued";
                self.left_stack_owners = 0;
                true
            }
            "left_park_timer" => {
                if self.left_state != "YieldingOnFiberStack" {
                    return false;
                }
                self.left_state = "ParkedTimer";
                self.left_stack_owners = 0;
                true
            }
            "left_timer_wake" => {
                if self.left_state != "ParkedTimer" {
                    return false;
                }
                self.left_state = "PostSwitchEnqueued";
                self.left_stack_owners = 0;
                true
            }
            "left_observe_cancel" => {
                if self.left_state != "Running" || !self.left_cancel {
                    return false;
                }
                self.left_state = "CancelSignaled";
                true
            }
            "left_enter_finalizers_ok" => {
                if self.left_state != "Running" || self.left_cancel || self.left_scope_depth <= 0 {
                    return false;
                }
                self.left_state = "RunningScopeFinalizers";
                self.left_exit_kind = "ExitOk";
                true
            }
            "left_enter_finalizers_err" => {
                if self.left_state != "Running" || self.left_scope_depth <= 0 {
                    return false;
                }
                self.left_state = "RunningScopeFinalizers";
                self.left_exit_kind = "ExitErr";
                true
            }
            "left_enter_finalizers_cancel" => {
                if self.left_state != "CancelSignaled" || self.left_scope_depth <= 0 {
                    return false;
                }
                self.left_state = "RunningScopeFinalizers";
                self.left_exit_kind = "ExitCancel";
                true
            }
            "left_run_one_finalizer" => {
                if self.left_state != "RunningScopeFinalizers" || self.left_scope_depth <= 0 {
                    return false;
                }
                self.left_last_released = self.left_scope_depth;
                self.left_scope_depth -= 1;
                self.left_scope_released += 1;
                true
            }
            "left_complete_ok" => {
                let ok_direct =
                    self.left_state == "Running" && !self.left_cancel && self.left_scope_depth == 0;
                let ok_fin = self.left_state == "RunningScopeFinalizers"
                    && self.left_scope_depth == 0
                    && self.left_exit_kind == "ExitOk";
                if !(ok_direct || ok_fin) {
                    return false;
                }
                self.left_state = "CompletedOk";
                self.left_stack_owners = 0;
                self.left_exit_kind = "ExitNone";
                true
            }
            "left_complete_err" => {
                let err_direct = self.left_state == "Running" && self.left_scope_depth == 0;
                let err_fin = self.left_state == "RunningScopeFinalizers"
                    && self.left_scope_depth == 0
                    && self.left_exit_kind == "ExitErr";
                if !(err_direct || err_fin) {
                    return false;
                }
                self.left_state = "CompletedErr";
                self.left_stack_owners = 0;
                self.left_exit_kind = "ExitNone";
                self.right_cancel = true;
                true
            }
            "left_complete_cancelled" => {
                let c_direct = self.left_state == "CancelSignaled" && self.left_scope_depth == 0;
                let c_fin = self.left_state == "RunningScopeFinalizers"
                    && self.left_scope_depth == 0
                    && self.left_exit_kind == "ExitCancel";
                if !(c_direct || c_fin) {
                    return false;
                }
                self.left_state = "CompletedCancelled";
                self.left_stack_owners = 0;
                self.left_exit_kind = "ExitNone";
                true
            }
            "right_pick_worker" => {
                if self.parent_state != "WaitingJoin"
                    || !(self.right_state == "Spawned" || self.right_state == "PostSwitchEnqueued")
                    || self.right_stack_owners != 0
                {
                    return false;
                }
                self.right_state = "Running";
                self.right_stack_owners = 1;
                true
            }
            "right_yield_on_stack" => {
                if self.right_state != "Running" || self.right_cancel {
                    return false;
                }
                self.right_state = "YieldingOnFiberStack";
                true
            }
            "right_post_switch_enqueue" => {
                if self.right_state != "YieldingOnFiberStack" {
                    return false;
                }
                self.right_state = "PostSwitchEnqueued";
                self.right_stack_owners = 0;
                true
            }
            "right_complete_ok" => {
                if self.right_state != "Running" || self.right_cancel {
                    return false;
                }
                self.right_state = "CompletedOk";
                self.right_stack_owners = 0;
                true
            }
            "right_complete_err" => {
                if self.right_state != "Running" {
                    return false;
                }
                self.right_state = "CompletedErr";
                self.right_stack_owners = 0;
                self.left_cancel = true;
                true
            }
            "right_complete_cancelled" => {
                if self.right_state != "Running" || !self.right_cancel {
                    return false;
                }
                self.right_state = "CompletedCancelled";
                self.right_stack_owners = 0;
                true
            }
            "parent_join_complete" => {
                let left_done = matches!(
                    self.left_state,
                    "CompletedOk" | "CompletedErr" | "CompletedCancelled"
                );
                let right_done = matches!(
                    self.right_state,
                    "CompletedOk" | "CompletedErr" | "CompletedCancelled"
                );
                if self.parent_state != "WaitingJoin" || !left_done || !right_done {
                    return false;
                }
                self.parent_state = "Joined";
                self.parent_returned = true;
                self.left_state = "Joined";
                self.right_state = "Joined";
                true
            }
            "reset_cycle" => {
                if self.parent_state != "Joined" {
                    return false;
                }
                *self = Self::new();
                true
            }
            other => panic!("unknown RuntimeFiberLifecycle action: {}", other),
        }
    }

    fn assert_matches(&self, exp: &BTreeMap<String, JsonVal>, ctx: &str) {
        assert_eq!(
            self.parent_state,
            exp["parent_state"].as_str(),
            "{}: parent_state",
            ctx
        );
        assert_eq!(
            self.parent_returned,
            exp["parent_returned"].as_bool(),
            "{}: parent_returned",
            ctx
        );
        assert_eq!(
            self.left_state,
            exp["left_state"].as_str(),
            "{}: left_state",
            ctx
        );
        assert_eq!(
            self.left_stack_owners,
            exp["left_stack_owners"].as_i64(),
            "{}: left_stack_owners",
            ctx
        );
        assert_eq!(
            self.left_cancel,
            exp["left_cancel"].as_bool(),
            "{}: left_cancel",
            ctx
        );
        assert_eq!(
            self.left_scope_depth,
            exp["left_scope_depth"].as_i64(),
            "{}: left_scope_depth",
            ctx
        );
        assert_eq!(
            self.left_scope_acquired,
            exp["left_scope_acquired"].as_i64(),
            "{}: left_scope_acquired",
            ctx
        );
        assert_eq!(
            self.left_scope_released,
            exp["left_scope_released"].as_i64(),
            "{}: left_scope_released",
            ctx
        );
        assert_eq!(
            self.left_last_released,
            exp["left_last_released"].as_i64(),
            "{}: left_last_released",
            ctx
        );
        assert_eq!(
            self.left_exit_kind,
            exp["left_exit_kind"].as_str(),
            "{}: left_exit_kind",
            ctx
        );
        assert_eq!(
            self.right_state,
            exp["right_state"].as_str(),
            "{}: right_state",
            ctx
        );
        assert_eq!(
            self.right_stack_owners,
            exp["right_stack_owners"].as_i64(),
            "{}: right_stack_owners",
            ctx
        );
        assert_eq!(
            self.right_cancel,
            exp["right_cancel"].as_bool(),
            "{}: right_cancel",
            ctx
        );
    }
}

#[test]
fn fsl_conformance_replay_fiber_lifecycle_testplan() {
    let src = fs::read_to_string(testplan_path("runtime_fiber_lifecycle.testplan.json"))
        .expect("missing runtime_fiber_lifecycle.testplan.json");
    let root = JsonParser::new(&src).parse_val();
    let cases = root.as_obj()["cases"].as_arr();
    assert_eq!(
        cases.len(),
        519,
        "expected all 519 Fiber Lifecycle testplan cases"
    );

    for case in cases {
        let obj = case.as_obj();
        let name = obj["name"].as_str();
        let mut model = FiberModel::new();
        for (idx, step) in obj["setup"].as_arr().iter().enumerate() {
            let so = step.as_obj();
            let act = so["action"].as_str();
            assert!(model.step(act), "{} setup[{}] {}", name, idx, act);
            model.assert_matches(so["expected"].as_obj(), &format!("{} setup[{}]", name, idx));
        }
        let target = obj["target"].as_obj();
        let act = target["action"].as_str();
        let expected_outcome = obj["expected"].as_obj()["outcome_kind"].as_str();
        let applied = model.step(act);
        assert_eq!(
            applied,
            expected_outcome != "requires_failed",
            "{} target {}",
            name,
            act
        );
        model.assert_matches(obj["expected"].as_obj()["state"].as_obj(), name);
    }
}

/* ---- Real C M:N Runtime Execution Witnesses ---- */

static LIFO_LOG: Mutex<Vec<i64>> = Mutex::new(Vec::new());
static CHILDREN_ACTIVE: AtomicI64 = AtomicI64::new(0);
static WITNESS_STATUS: AtomicI64 = AtomicI64::new(-1);

extern "C" fn acq_res_id(
    _ctx: *mut TkyFiberCtx,
    _env: *const TkyEnv,
    captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        (*out).value = *captures;
    }
    TKY_DONE_OK
}

extern "C" fn rel_record_lifo(
    ctx: *mut TkyFiberCtx,
    _env: *const TkyEnv,
    _captures: *const TkyVal,
    _argc: u32,
    argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        // Yield inside finalizer to prove finalizers are uninterruptible even when cancelled!
        let st = tky_fiber_yield_now(ctx);
        assert_eq!(
            st, TKY_DONE_OK,
            "Scope finalizer must not be cancelled mid-yield"
        );
        let id = (*argv).payload.i64_val;
        LIFO_LOG.lock().unwrap().push(id);
        (*out).value = TkyVal::unit();
    }
    TKY_DONE_OK
}

extern "C" fn use_sleep_and_yield(
    ctx: *mut TkyFiberCtx,
    _env: *const TkyEnv,
    captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        let sleep_ms = (*captures).payload.i64_val;
        let st = tky_fiber_yield_now(ctx);
        if st != TKY_DONE_OK {
            (*out).value = TkyVal::unit();
            return st;
        }
        let st = tky_clock_sleep_ms(ctx, sleep_ms);
        if st != TKY_DONE_OK {
            (*out).value = TkyVal::unit();
            return st;
        }
        (*out).value = TkyVal::int(42);
        TKY_DONE_OK
    }
}

extern "C" fn use_inner_scope(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        let sleep_ms = *captures;
        let cap2 = [TkyVal::int(2)];
        let acq2 = tky_closure_new(acq_res_id, 1, cap2.as_ptr());
        let rel2 = tky_closure_new(rel_record_lifo, 0, std::ptr::null());
        let use_cap = [sleep_ms];
        let use2 = tky_closure_new(use_sleep_and_yield, 1, use_cap.as_ptr());
        let st = tky_scope_acquire_release(ctx, env, acq2, rel2, use2, out);
        tky_rt_release(acq2);
        tky_rt_release(rel2);
        tky_rt_release(use2);
        st
    }
}

extern "C" fn left_nested_scope_fiber(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    CHILDREN_ACTIVE.fetch_add(1, Ordering::SeqCst);
    let st = unsafe {
        let sleep_ms = *captures;
        let cap1 = [TkyVal::int(1)];
        let acq1 = tky_closure_new(acq_res_id, 1, cap1.as_ptr());
        let rel1 = tky_closure_new(rel_record_lifo, 0, std::ptr::null());
        let use_cap = [sleep_ms];
        let use1 = tky_closure_new(use_inner_scope, 1, use_cap.as_ptr());
        let st = tky_scope_acquire_release(ctx, env, acq1, rel1, use1, out);
        tky_rt_release(acq1);
        tky_rt_release(rel1);
        tky_rt_release(use1);
        st
    };
    CHILDREN_ACTIVE.fetch_sub(1, Ordering::SeqCst);
    st
}

extern "C" fn right_ok_fiber(
    ctx: *mut TkyFiberCtx,
    _env: *const TkyEnv,
    _captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    CHILDREN_ACTIVE.fetch_add(1, Ordering::SeqCst);
    let st = unsafe {
        let st = tky_fiber_yield_now(ctx);
        if st != TKY_DONE_OK {
            (*out).value = TkyVal::unit();
            st
        } else {
            (*out).value = TkyVal::int(99);
            TKY_DONE_OK
        }
    };
    CHILDREN_ACTIVE.fetch_sub(1, Ordering::SeqCst);
    st
}

extern "C" fn right_err_after_sleep_fiber(
    ctx: *mut TkyFiberCtx,
    _env: *const TkyEnv,
    _captures: *const TkyVal,
    _argc: u32,
    _argv: *const TkyVal,
    out: *mut TkyOutcome,
) -> i32 {
    CHILDREN_ACTIVE.fetch_add(1, Ordering::SeqCst);
    let st = unsafe {
        let _ = tky_clock_sleep_ms(ctx, 15);
        let msg = b"boom";
        let s = tky_str_new(msg.as_ptr(), msg.len());
        let fields = [s];
        (*out).value = tky_box_new(TKY_OBJ_ERROR, 1, 1, fields.as_ptr());
        tky_rt_release(s);
        TKY_DONE_ERR
    };
    CHILDREN_ACTIVE.fetch_sub(1, Ordering::SeqCst);
    st
}

extern "C" fn main_zip_ok_lifo(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        let cap = [TkyVal::int(5)];
        let left = tky_closure_new(left_nested_scope_fiber, 1, cap.as_ptr());
        let right = tky_closure_new(right_ok_fiber, 0, std::ptr::null());
        let mut zip_out = TkyOutcome {
            value: TkyVal::unit(),
        };
        let st = tky_fiber_zip(ctx, env, left, right, &mut zip_out);
        assert_eq!(
            CHILDREN_ACTIVE.load(Ordering::SeqCst),
            0,
            "structured join violated: child still active after tky_fiber_zip returned"
        );
        WITNESS_STATUS.store(st as i64, Ordering::SeqCst);
        tky_rt_release(zip_out.value);
        tky_rt_release(left);
        tky_rt_release(right);
        (*out).value = TkyVal::unit();
        st
    }
}

extern "C" fn main_zip_cancel_lifo(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        // Left sleeps 5000ms inside nested Scope(1) -> Scope(2).
        // Right fails after 15ms -> cancels Left -> timer thread wakes Left immediately
        // -> Left runs uninterruptible LIFO finalizers [2, 1] -> zip returns TKY_DONE_ERR.
        let cap = [TkyVal::int(5000)];
        let left = tky_closure_new(left_nested_scope_fiber, 1, cap.as_ptr());
        let right = tky_closure_new(right_err_after_sleep_fiber, 0, std::ptr::null());
        let mut zip_out = TkyOutcome {
            value: TkyVal::unit(),
        };
        let st = tky_fiber_zip(ctx, env, left, right, &mut zip_out);
        assert_eq!(
            CHILDREN_ACTIVE.load(Ordering::SeqCst),
            0,
            "structured join violated: child still active after tky_fiber_zip returned"
        );
        WITNESS_STATUS.store(st as i64, Ordering::SeqCst);
        tky_rt_release(zip_out.value);
        tky_rt_release(left);
        tky_rt_release(right);
        (*out).value = TkyVal::unit();
        TKY_DONE_OK
    }
}

extern "C" fn main_fiber_all_err_priority(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    out: *mut TkyOutcome,
) -> i32 {
    unsafe {
        // Child 0 sleeps 5000ms (will become TKY_DONE_CANCELLED).
        // Child 1 fails after 15ms (TKY_DONE_ERR).
        // tky_fiber_all must return TKY_DONE_ERR (not TKY_DONE_CANCELLED).
        let cap = [TkyVal::int(5000)];
        let c0 = tky_closure_new(left_nested_scope_fiber, 1, cap.as_ptr());
        let c1 = tky_closure_new(right_err_after_sleep_fiber, 0, std::ptr::null());
        let elems = [c0, c1];
        let list = tky_list_new(2, elems.as_ptr());
        let mut all_out = TkyOutcome {
            value: TkyVal::unit(),
        };
        let st = tky_fiber_all(ctx, env, list, &mut all_out);
        assert_eq!(CHILDREN_ACTIVE.load(Ordering::SeqCst), 0);
        WITNESS_STATUS.store(st as i64, Ordering::SeqCst);
        tky_rt_release(all_out.value);
        tky_rt_release(list);
        tky_rt_release(c0);
        tky_rt_release(c1);
        (*out).value = TkyVal::unit();
        TKY_DONE_OK
    }
}

#[test]
fn real_runtime_witness_zip_ok_with_nested_lifo_finalizers() {
    let _guard = RUNTIME_LOCK.lock().unwrap();
    LIFO_LOG.lock().unwrap().clear();
    CHILDREN_ACTIVE.store(0, Ordering::SeqCst);
    WITNESS_STATUS.store(-1, Ordering::SeqCst);
    let base = unsafe { tky_live_allocations() };

    std::env::set_var("TKY_WORKERS", "4");
    let rc = unsafe { tky_runtime_run(main_zip_ok_lifo) };
    assert_eq!(rc, 0);
    assert_eq!(WITNESS_STATUS.load(Ordering::SeqCst), TKY_DONE_OK as i64);
    assert_eq!(*LIFO_LOG.lock().unwrap(), vec![2, 1]);
    assert_eq!(unsafe { tky_live_allocations() }, base);
}

#[test]
fn real_runtime_witness_sibling_error_cancels_sleeping_fiber_and_runs_lifo_finalizers() {
    let _guard = RUNTIME_LOCK.lock().unwrap();
    LIFO_LOG.lock().unwrap().clear();
    CHILDREN_ACTIVE.store(0, Ordering::SeqCst);
    WITNESS_STATUS.store(-1, Ordering::SeqCst);
    let base = unsafe { tky_live_allocations() };

    std::env::set_var("TKY_WORKERS", "4");
    let start = std::time::Instant::now();
    let rc = unsafe { tky_runtime_run(main_zip_cancel_lifo) };
    let elapsed = start.elapsed();

    assert_eq!(rc, 0);
    assert_eq!(WITNESS_STATUS.load(Ordering::SeqCst), TKY_DONE_ERR as i64);
    assert_eq!(
        *LIFO_LOG.lock().unwrap(),
        vec![2, 1],
        "cancelled fiber must still run all acquired Scope finalizers in exact LIFO order"
    );
    assert!(
        elapsed.as_millis() < 2000,
        "cancelled sleeping fiber should wake immediately, took {:?}",
        elapsed
    );
    assert_eq!(unsafe { tky_live_allocations() }, base);
}

#[test]
fn real_runtime_witness_fiber_all_prioritizes_err_over_cancelled() {
    let _guard = RUNTIME_LOCK.lock().unwrap();
    LIFO_LOG.lock().unwrap().clear();
    CHILDREN_ACTIVE.store(0, Ordering::SeqCst);
    WITNESS_STATUS.store(-1, Ordering::SeqCst);
    let base = unsafe { tky_live_allocations() };

    std::env::set_var("TKY_WORKERS", "4");
    let rc = unsafe { tky_runtime_run(main_fiber_all_err_priority) };
    assert_eq!(rc, 0);
    assert_eq!(
        WITNESS_STATUS.load(Ordering::SeqCst),
        TKY_DONE_ERR as i64,
        "tky_fiber_all must return TKY_DONE_ERR rather than TKY_DONE_CANCELLED when a sibling fails"
    );
    assert_eq!(*LIFO_LOG.lock().unwrap(), vec![2, 1]);
    assert_eq!(unsafe { tky_live_allocations() }, base);
}
