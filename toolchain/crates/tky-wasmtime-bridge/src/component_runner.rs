use std::time::Instant;

use serde::Serialize;
use serde_json::{Value as JsonValue, json};
use wasmtime::component::{Component, Linker, Type, Val};
use wasmtime::{Engine, Store};
use wasmtime_wasi::{ResourceTable, WasiCtx, WasiCtxBuilder, WasiCtxView, WasiView};

use crate::engine::{
    BridgeError, DEFAULT_CORE_FUEL_LIMIT, DEFAULT_FUEL_YIELD_INTERVAL, build_tokio_runtime,
};

#[derive(Debug, Clone, Serialize)]
pub struct ComponentRunResponse {
    pub ok: bool,
    pub output: String,
    pub result_json: String,
    pub live_allocations: i64,
    pub elapsed_us: u64,
}

struct ComponentHostState {
    wasi: WasiCtx,
    table: ResourceTable,
}

impl ComponentHostState {
    fn new(args: &[String]) -> Self {
        let mut builder = WasiCtxBuilder::new();
        builder.inherit_stdio();
        if !args.is_empty() {
            builder.args(args);
        }
        Self {
            wasi: builder.build(),
            table: ResourceTable::new(),
        }
    }
}

impl WasiView for ComponentHostState {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

fn split_top_level(input: &str, delimiter: char) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut depth_paren = 0usize;
    let mut depth_brace = 0usize;
    let mut depth_bracket = 0usize;
    let mut in_quote = false;
    let mut escaped = false;
    let mut start = 0usize;

    for (idx, ch) in input.char_indices() {
        if in_quote {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_quote = false;
            }
            continue;
        }
        match ch {
            '"' => in_quote = true,
            '(' => depth_paren += 1,
            ')' => depth_paren = depth_paren.saturating_sub(1),
            '{' => depth_brace += 1,
            '}' => depth_brace = depth_brace.saturating_sub(1),
            '[' => depth_bracket += 1,
            ']' => depth_bracket = depth_bracket.saturating_sub(1),
            c if c == delimiter && depth_paren == 0 && depth_brace == 0 && depth_bracket == 0 => {
                parts.push(input[start..idx].trim());
                start = idx + ch.len_utf8();
            }
            _ => {}
        }
    }
    let tail = input[start..].trim();
    if !tail.is_empty() || !parts.is_empty() {
        parts.push(tail);
    }
    parts
}

fn parse_invoke_expr(expr: &str) -> Result<(&str, Vec<&str>), BridgeError> {
    let trimmed = expr.trim();
    if trimmed.is_empty() {
        return Ok(("", Vec::new()));
    }
    if let Some(open_idx) = trimmed.find('(') {
        if !trimmed.ends_with(')') {
            return Err(BridgeError::invalid_input(format!(
                "unterminated invoke expression: `{expr}`"
            )));
        }
        let name = trimmed[..open_idx].trim();
        let inner = trimmed[open_idx + 1..trimmed.len() - 1].trim();
        if name.is_empty() {
            return Err(BridgeError::invalid_input(format!(
                "missing function name in invoke expression: `{expr}`"
            )));
        }
        Ok((name, split_top_level(inner, ',')))
    } else {
        Ok((trimmed, Vec::new()))
    }
}

fn parse_wave_string(raw: &str) -> Result<String, BridgeError> {
    let trimmed = raw.trim();
    if trimmed.starts_with('"') {
        serde_json::from_str::<String>(trimmed).map_err(|e| {
            BridgeError::invalid_input(format!("invalid string argument `{raw}`: {e}"))
        })
    } else {
        Ok(trimmed.to_string())
    }
}

fn parse_wave_value(raw: &str, ty: &Type) -> Result<Val, BridgeError> {
    let s = raw.trim();
    match ty {
        Type::Bool => match s {
            "true" => Ok(Val::Bool(true)),
            "false" => Ok(Val::Bool(false)),
            _ => Err(BridgeError::invalid_input(format!(
                "expected bool, got `{s}`"
            ))),
        },
        Type::S8 => s
            .parse::<i8>()
            .map(Val::S8)
            .map_err(|e| BridgeError::invalid_input(format!("invalid s8 `{s}`: {e}"))),
        Type::U8 => s
            .parse::<u8>()
            .map(Val::U8)
            .map_err(|e| BridgeError::invalid_input(format!("invalid u8 `{s}`: {e}"))),
        Type::S16 => s
            .parse::<i16>()
            .map(Val::S16)
            .map_err(|e| BridgeError::invalid_input(format!("invalid s16 `{s}`: {e}"))),
        Type::U16 => s
            .parse::<u16>()
            .map(Val::U16)
            .map_err(|e| BridgeError::invalid_input(format!("invalid u16 `{s}`: {e}"))),
        Type::S32 => s
            .parse::<i32>()
            .map(Val::S32)
            .map_err(|e| BridgeError::invalid_input(format!("invalid s32 `{s}`: {e}"))),
        Type::U32 => s
            .parse::<u32>()
            .map(Val::U32)
            .map_err(|e| BridgeError::invalid_input(format!("invalid u32 `{s}`: {e}"))),
        Type::S64 => s
            .parse::<i64>()
            .map(Val::S64)
            .map_err(|e| BridgeError::invalid_input(format!("invalid s64 `{s}`: {e}"))),
        Type::U64 => s
            .parse::<u64>()
            .map(Val::U64)
            .map_err(|e| BridgeError::invalid_input(format!("invalid u64 `{s}`: {e}"))),
        Type::Float32 => s
            .parse::<f32>()
            .map(Val::Float32)
            .map_err(|e| BridgeError::invalid_input(format!("invalid f32 `{s}`: {e}"))),
        Type::Float64 => s
            .parse::<f64>()
            .map(Val::Float64)
            .map_err(|e| BridgeError::invalid_input(format!("invalid f64 `{s}`: {e}"))),
        Type::String => Ok(Val::String(parse_wave_string(s)?)),
        Type::Char => {
            let text = parse_wave_string(s)?;
            let mut chars = text.chars();
            match (chars.next(), chars.next()) {
                (Some(ch), None) => Ok(Val::Char(ch)),
                _ => Err(BridgeError::invalid_input(
                    "expected exactly one Unicode scalar",
                )),
            }
        }
        Type::Record(rec_ty) => {
            if !s.starts_with('{') || !s.ends_with('}') {
                return Err(BridgeError::invalid_input(format!(
                    "expected record `{{...}}`, got `{s}`"
                )));
            }
            let inner = s[1..s.len() - 1].trim();
            let entries = split_top_level(inner, ',');
            let mut field_vals = Vec::with_capacity(entries.len());
            for entry in entries {
                let (k, v_raw) = entry.split_once(':').ok_or_else(|| {
                    BridgeError::invalid_input(format!("invalid record field `{entry}`"))
                })?;
                let field_name = k.trim().trim_matches('"');
                let field_ty = rec_ty
                    .fields()
                    .find(|f| f.name == field_name)
                    .map(|f| f.ty)
                    .ok_or_else(|| {
                        BridgeError::invalid_input(format!("unknown record field `{field_name}`"))
                    })?;
                field_vals.push((field_name.to_string(), parse_wave_value(v_raw, &field_ty)?));
            }
            Ok(Val::Record(field_vals))
        }
        Type::List(list_ty) => {
            if !s.starts_with('[') || !s.ends_with(']') {
                return Err(BridgeError::invalid_input(format!(
                    "expected list `[...]`, got `{s}`"
                )));
            }
            let inner = s[1..s.len() - 1].trim();
            if inner.is_empty() {
                return Ok(Val::List(Vec::new()));
            }
            let elem_ty = list_ty.ty();
            let mut out = Vec::new();
            for item in split_top_level(inner, ',') {
                out.push(parse_wave_value(item, &elem_ty)?);
            }
            Ok(Val::List(out))
        }
        Type::Tuple(tup_ty) => {
            if !s.starts_with('(') || !s.ends_with(')') {
                return Err(BridgeError::invalid_input(format!(
                    "expected tuple `(...)`, got `{s}`"
                )));
            }
            let inner = s[1..s.len() - 1].trim();
            let items = split_top_level(inner, ',');
            let tys: Vec<Type> = tup_ty.types().collect();
            if items.len() != tys.len() {
                return Err(BridgeError::invalid_input(format!(
                    "tuple arity mismatch: expected {}, got {}",
                    tys.len(),
                    items.len()
                )));
            }
            let mut vals = Vec::with_capacity(tys.len());
            for (item, item_ty) in items.iter().zip(tys.iter()) {
                vals.push(parse_wave_value(item, item_ty)?);
            }
            Ok(Val::Tuple(vals))
        }
        Type::Option(opt_ty) => {
            if s == "none" {
                Ok(Val::Option(None))
            } else if let Some(rest) = s.strip_prefix("some(").and_then(|r| r.strip_suffix(')')) {
                Ok(Val::Option(Some(Box::new(parse_wave_value(
                    rest,
                    &opt_ty.ty(),
                )?))))
            } else {
                Err(BridgeError::invalid_input(format!(
                    "expected `none` or `some(...)`, got `{s}`"
                )))
            }
        }
        Type::Result(res_ty) => {
            if s == "ok" {
                Ok(Val::Result(Ok(None)))
            } else if s == "err" {
                Ok(Val::Result(Err(None)))
            } else if let Some(rest) = s.strip_prefix("ok(").and_then(|r| r.strip_suffix(')')) {
                match res_ty.ok() {
                    Some(t) => Ok(Val::Result(Ok(Some(Box::new(parse_wave_value(rest, &t)?))))),
                    None => Ok(Val::Result(Ok(None))),
                }
            } else if let Some(rest) = s.strip_prefix("err(").and_then(|r| r.strip_suffix(')')) {
                match res_ty.err() {
                    Some(t) => Ok(Val::Result(Err(Some(Box::new(parse_wave_value(
                        rest, &t,
                    )?))))),
                    None => Ok(Val::Result(Err(None))),
                }
            } else {
                Err(BridgeError::invalid_input(format!(
                    "expected `ok(...)` or `err(...)`, got `{s}`"
                )))
            }
        }
        Type::Variant(var_ty) => {
            let (case_name, payload_raw) = if let Some(open) = s.find('(') {
                if !s.ends_with(')') {
                    return Err(BridgeError::invalid_input(format!(
                        "unterminated variant `{s}`"
                    )));
                }
                (&s[..open], Some(&s[open + 1..s.len() - 1]))
            } else {
                (s, None)
            };
            let case = var_ty
                .cases()
                .find(|c| c.name == case_name)
                .ok_or_else(|| {
                    BridgeError::invalid_input(format!("unknown variant case `{case_name}`"))
                })?;
            let payload = match (case.ty, payload_raw) {
                (Some(t), Some(raw_p)) => Some(Box::new(parse_wave_value(raw_p, &t)?)),
                (None, None) => None,
                _ => {
                    return Err(BridgeError::invalid_input(format!(
                        "variant case `{case_name}` payload mismatch"
                    )));
                }
            };
            Ok(Val::Variant(case_name.to_string(), payload))
        }
        _ => Err(BridgeError::invalid_input(format!(
            "unsupported component argument type for `{s}`"
        ))),
    }
}

fn wave_sequence(values: &[Val]) -> String {
    values
        .iter()
        .map(format_wave_val)
        .collect::<Vec<_>>()
        .join(", ")
}

fn render_results(values: &[Val]) -> (String, String) {
    let json = match values {
        [] => JsonValue::Null,
        [single] => val_to_json(single),
        many => JsonValue::Array(many.iter().map(val_to_json).collect()),
    };
    (wave_sequence(values), json.to_string())
}

fn format_wave_val(val: &Val) -> String {
    match val {
        Val::Bool(b) => b.to_string(),
        Val::S8(v) => v.to_string(),
        Val::U8(v) => v.to_string(),
        Val::S16(v) => v.to_string(),
        Val::U16(v) => v.to_string(),
        Val::S32(v) => v.to_string(),
        Val::U32(v) => v.to_string(),
        Val::S64(v) => v.to_string(),
        Val::U64(v) => v.to_string(),
        Val::Float32(v) => v.to_string(),
        Val::Float64(v) => v.to_string(),
        Val::Char(c) => serde_json::to_string(&c.to_string()).unwrap_or_default(),
        Val::String(s) => serde_json::to_string(s).unwrap_or_default(),
        Val::List(items) | Val::FixedLengthList(items) => {
            format!("[{}]", wave_sequence(items))
        }
        Val::Map(entries) => {
            let parts: Vec<String> = entries
                .iter()
                .map(|(k, v)| format!("{}: {}", format_wave_val(k), format_wave_val(v)))
                .collect();
            format!("{{{}}}", parts.join(", "))
        }
        Val::Tuple(items) => {
            format!("({})", wave_sequence(items))
        }
        Val::Record(fields) => {
            let parts: Vec<String> = fields
                .iter()
                .map(|(k, v)| format!("{k}: {}", format_wave_val(v)))
                .collect();
            format!("{{{}}}", parts.join(", "))
        }
        Val::Enum(name) => name.clone(),
        Val::Variant(name, None) => name.clone(),
        Val::Variant(name, Some(payload)) => format!("{name}({})", format_wave_val(payload)),
        Val::Option(None) => "none".to_string(),
        Val::Option(Some(inner)) => format!("some({})", format_wave_val(inner)),
        Val::Result(Ok(None)) => "ok".to_string(),
        Val::Result(Ok(Some(inner))) => format!("ok({})", format_wave_val(inner)),
        Val::Result(Err(None)) => "err".to_string(),
        Val::Result(Err(Some(inner))) => format!("err({})", format_wave_val(inner)),
        Val::Flags(flags) => {
            format!("{{{}}}", flags.join(", "))
        }
        Val::Resource(_) => "<resource>".to_string(),
        Val::Future(_) => "<future>".to_string(),
        Val::Stream(_) => "<stream>".to_string(),
        Val::ErrorContext(_) => "<error-context>".to_string(),
    }
}

fn val_to_json(val: &Val) -> JsonValue {
    match val {
        Val::Bool(b) => json!(b),
        Val::S8(v) => json!(v),
        Val::U8(v) => json!(v),
        Val::S16(v) => json!(v),
        Val::U16(v) => json!(v),
        Val::S32(v) => json!(v),
        Val::U32(v) => json!(v),
        Val::S64(v) => json!(v),
        Val::U64(v) => json!(v),
        Val::Float32(v) => json!(v),
        Val::Float64(v) => json!(v),
        Val::Char(c) => json!(c.to_string()),
        Val::String(s) => json!(s),
        Val::List(items) | Val::FixedLengthList(items) | Val::Tuple(items) => {
            JsonValue::Array(items.iter().map(val_to_json).collect())
        }
        Val::Map(entries) => {
            let mut map = serde_json::Map::new();
            for (k, v) in entries {
                map.insert(format_wave_val(k), val_to_json(v));
            }
            JsonValue::Object(map)
        }
        Val::Record(fields) => {
            let mut map = serde_json::Map::new();
            for (k, v) in fields {
                map.insert(k.clone(), val_to_json(v));
            }
            JsonValue::Object(map)
        }
        Val::Enum(name) => json!(name),
        Val::Variant(name, None) => json!({ "case": name }),
        Val::Variant(name, Some(payload)) => json!({ "case": name, "value": val_to_json(payload) }),
        Val::Option(None) => JsonValue::Null,
        Val::Option(Some(inner)) => val_to_json(inner),
        Val::Result(Ok(None)) => json!({ "ok": JsonValue::Null }),
        Val::Result(Ok(Some(inner))) => json!({ "ok": val_to_json(inner) }),
        Val::Result(Err(None)) => json!({ "err": JsonValue::Null }),
        Val::Result(Err(Some(inner))) => json!({ "err": val_to_json(inner) }),
        Val::Flags(flags) => json!(flags),
        Val::Resource(_) => json!("<resource>"),
        Val::Future(_) => json!("<future>"),
        Val::Stream(_) => json!("<stream>"),
        Val::ErrorContext(_) => json!("<error-context>"),
    }
}

async fn query_component_live_allocations(
    store: &mut Store<ComponentHostState>,
    instance: &wasmtime::component::Instance,
) -> i64 {
    for name in ["live-allocations", "tky_live_allocations"] {
        if let Some(func) = instance.get_func(&mut *store, name) {
            let mut results = vec![Val::S64(0)];
            if func
                .call_async(&mut *store, &[], &mut results)
                .await
                .is_ok()
            {
                return match results.first() {
                    Some(Val::S64(v)) => *v,
                    Some(Val::U64(v)) => i64::try_from(*v).unwrap_or(i64::MAX),
                    Some(Val::S32(v)) => i64::from(*v),
                    Some(Val::U32(v)) => i64::from(*v),
                    _ => 0,
                };
            }
        }
    }
    0
}

pub async fn run_component_bytes_async(
    engine: &Engine,
    bytes: &[u8],
    invoke: &str,
    extra_args: Vec<String>,
) -> Result<ComponentRunResponse, BridgeError> {
    run_invocation(engine, bytes, invoke, extra_args, None).await
}

pub(crate) async fn run_invocation(
    engine: &Engine,
    bytes: &[u8],
    invoke: &str,
    extra_args: Vec<String>,
    fields: Option<Vec<String>>,
) -> Result<ComponentRunResponse, BridgeError> {
    let started = Instant::now();
    let component = Component::new(engine, bytes)
        .map_err(|e| BridgeError::compile_error(format!("failed to compile component: {e}")))?;

    let mut linker: Linker<ComponentHostState> = Linker::new(engine);
    wasmtime_wasi::p2::add_to_linker_async(&mut linker)
        .map_err(|e| BridgeError::compile_error(format!("failed to link WASI 0.2: {e}")))?;

    let mut store = Store::new(engine, ComponentHostState::new(&extra_args));
    store
        .set_fuel(DEFAULT_CORE_FUEL_LIMIT)
        .map_err(|e| BridgeError::runtime_trap(format!("set_fuel failed: {e}")))?;
    store
        .fuel_async_yield_interval(Some(DEFAULT_FUEL_YIELD_INTERVAL))
        .map_err(|e| BridgeError::runtime_trap(format!("fuel_async_yield_interval failed: {e}")))?;

    let instance = linker
        .instantiate_async(&mut store, &component)
        .await
        .map_err(|e| BridgeError::compile_error(format!("component instantiation failed: {e}")))?;

    let (output, result_json) = if !invoke.trim().is_empty() {
        let (fn_name, parsed_args) = match &fields {
            Some(values) => (invoke, values.iter().map(String::as_str).collect()),
            None => parse_invoke_expr(invoke)?,
        };
        let arg_strs = if parsed_args.is_empty() && !extra_args.is_empty() {
            extra_args.iter().map(String::as_str).collect()
        } else {
            parsed_args
        };
        let func = instance.get_func(&mut store, fn_name).ok_or_else(|| {
            BridgeError::invalid_input(format!("component export `{fn_name}` not found"))
        })?;
        let func_ty = func.ty(&store);
        let param_tys: Vec<Type> = func_ty.params().map(|(_, ty)| ty).collect();
        if param_tys.len() != arg_strs.len() {
            return Err(BridgeError::invalid_input(format!(
                "component export `{fn_name}` expects {} arg(s), got {}",
                param_tys.len(),
                arg_strs.len()
            )));
        }
        let mut param_vals = Vec::with_capacity(param_tys.len());
        for (raw, ty) in arg_strs.iter().zip(param_tys.iter()) {
            param_vals.push(parse_wave_value(raw, ty)?);
        }
        let result_count = func_ty.results().len();
        let mut results = vec![Val::Bool(false); result_count];
        func.call_async(&mut store, &param_vals, &mut results)
            .await
            .map_err(|e| {
                BridgeError::runtime_trap(format!("component call `{fn_name}` trapped: {e}"))
            })?;
        render_results(&results)
    } else if let Ok(cmd) =
        wasmtime_wasi::p2::bindings::Command::instantiate_async(&mut store, &component, &linker)
            .await
    {
        let res = cmd
            .wasi_cli_run()
            .call_run(&mut store)
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("wasi:cli/run trapped: {e}")))?;
        match res {
            Ok(()) => ("ok".to_string(), json!({"ok": true}).to_string()),
            Err(()) => return Err(BridgeError::runtime_trap("wasi:cli/run returned error")),
        }
    } else if let Some(func) = instance
        .get_func(&mut store, "run")
        .or_else(|| instance.get_func(&mut store, "main"))
    {
        let result_count = func.ty(&store).results().len();
        let mut results = vec![Val::Bool(false); result_count];
        func.call_async(&mut store, &[], &mut results)
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("component entry trapped: {e}")))?;
        render_results(&results)
    } else {
        return Err(BridgeError::invalid_input(
            "component has no `wasi:cli/run`, `run`, or `main` export; pass --invoke <fn>",
        ));
    };

    let live_allocations = query_component_live_allocations(&mut store, &instance).await;
    if live_allocations != 0 {
        return Err(BridgeError::allocation_leak(format!(
            "component leaked {live_allocations} Perceus RC allocation(s)"
        )));
    }
    let elapsed_us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
    Ok(ComponentRunResponse {
        ok: true,
        output,
        result_json,
        live_allocations,
        elapsed_us,
    })
}

pub fn run_component(
    engine: &Engine,
    wasm_path: &str,
    invoke: &str,
    args: Vec<String>,
) -> Result<ComponentRunResponse, BridgeError> {
    run_component_fields(engine, wasm_path, invoke, args, None)
}

pub(crate) fn run_component_fields(
    engine: &Engine,
    wasm_path: &str,
    invoke: &str,
    args: Vec<String>,
    fields: Option<Vec<String>>,
) -> Result<ComponentRunResponse, BridgeError> {
    if wasm_path.trim().is_empty() {
        return Err(BridgeError::invalid_input("wasm_path must not be empty"));
    }
    let bytes = std::fs::read(wasm_path)
        .map_err(|e| BridgeError::io_failure(format!("failed to read `{wasm_path}`: {e}")))?;
    let runtime = build_tokio_runtime()?;
    runtime.block_on(run_invocation(engine, &bytes, invoke, args, fields))
}

#[cfg(test)]
mod invoke_tests {
    use super::*;

    #[test]
    fn borrows_top_level_wave_arguments() {
        let expr = r#" run( [1, 2], some("a,b"), {x: 1, y: 2} ) "#;
        let (name, args) = parse_invoke_expr(expr).unwrap();
        assert_eq!(name, "run");
        assert_eq!(args, ["[1, 2]", r#"some("a,b")"#, "{x: 1, y: 2}"]);
        assert!(parse_invoke_expr("run()").unwrap().1.is_empty());
        assert!(parse_invoke_expr("run(").is_err());
    }
    #[test]
    fn scalar_boundaries_preserve_wave_and_json() -> Result<(), BridgeError> {
        for (ty, valid, invalid) in [
            (Type::S8, "-128", "-129"),
            (Type::U8, "255", "256"),
            (Type::S16, "-32768", "-32769"),
            (Type::U16, "65535", "-1"),
            (Type::S32, "-2147483648", "2147483648"),
            (Type::U32, "4294967295", "4294967296"),
            (Type::S64, "-9223372036854775808", "9223372036854775808"),
            (Type::U64, "18446744073709551615", "18446744073709551616"),
            (Type::Float32, "-1.25", "1.2.3"),
            (Type::Float64, "0.125", "1e"),
            (Type::Bool, "true", "1"),
            (Type::Bool, "false", "False"),
            (Type::Char, r#""月""#, "xy"),
            (Type::String, r#""a\n\"b""#, r#""unterminated"#),
        ] {
            let value = parse_wave_value(valid, &ty)?;
            assert_eq!(
                render_results(&[value]),
                (valid.to_owned(), valid.to_owned())
            );
            assert!(parse_wave_value(invalid, &ty).is_err(), "{invalid}");
        }
        assert!(parse_wave_value(r#""""#, &Type::Char).is_err());
        assert!(parse_invoke_expr("(1)").is_err());
        assert_eq!(parse_invoke_expr("  ")?, ("", Vec::<&str>::new()));
        assert_eq!(parse_invoke_expr(" main ")?, ("main", Vec::<&str>::new()));
        Ok(())
    }

    #[test]
    fn nested_values_retain_tags_and_order_in_wave() {
        let record = Val::Record(vec![
            ("color".into(), Val::Enum("blue".into())),
            (
                "flags".into(),
                Val::Flags(vec!["read".into(), "write".into()]),
            ),
            (
                "items".into(),
                Val::List(vec![
                    Val::Option(None),
                    Val::Option(Some(Box::new(Val::Variant("idle".into(), None)))),
                ]),
            ),
            ("pair".into(), Val::Tuple(vec![Val::Bool(true), Val::U8(2)])),
        ]);
        assert_eq!(
            format_wave_val(&record),
            "{color: blue, flags: {read, write}, items: [none, some(idle)], pair: (true, 2)}"
        );
        assert_eq!(
            val_to_json(&record),
            json!({
                "color":"blue", "flags":["read","write"], "items":[null,{"case":"idle"}], "pair":[true,2]
            })
        );
        let map = Val::Map(vec![(Val::U32(7), Val::FixedLengthList(vec![Val::S8(-1)]))]);
        let variant = Val::Variant("data".into(), Some(Box::new(map)));
        assert_eq!(format_wave_val(&variant), "data({7: [-1]})");
        assert_eq!(
            val_to_json(&variant),
            json!({"case":"data","value":{"7":[-1]}})
        );
    }

    #[test]
    fn result_arity_and_payloads_are_distinct() {
        assert_eq!(render_results(&[]), (String::new(), "null".to_owned()));
        let values = [
            Val::Result(Ok(None)),
            Val::Result(Ok(Some(Box::new(Val::U8(1))))),
            Val::Result(Err(None)),
            Val::Result(Err(Some(Box::new(Val::String("bad".into()))))),
        ];
        let (wave, json) = render_results(&values);
        assert_eq!(wave, r#"ok, ok(1), err, err("bad")"#);
        assert_eq!(json, r#"[{"ok":null},{"ok":1},{"err":null},{"err":"bad"}]"#);
    }
}
