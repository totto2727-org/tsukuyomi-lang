---
title: "Capabilities & Layers"
description: "Declare typed dependencies with capability, wire implementations via layer / scoped layer / Layer.provideMerge, and inspect the 12 built-in capabilities."
section: "Language Guide"
sectionOrder: 2
group: "Effects & Error Handling"
groupOrder: 4
order: 2
slug: "language/capabilities-and-layers"
---

# Capabilities & Layers

Capabilities declare what external resources or services a function requires (`with { R }`). Layers supply concrete implementations at the application edge or in unit tests with zero hidden globals.

## Defining a Capability and Layers

```tky
pub capability Mailer {
  send : String -> String -> Unit ! Never
}

pub layer LiveMailer : Mailer with { Io } = {
  send = \to subject -> @io.println ("MAIL to=" ++ to ++ " subject=" ++ subject)
}

pub layer NoopMailer : Mailer = {
  send = \_ _ -> ()
}

pub fn notifyWelcome : String -> Unit with { Mailer }
pub fn notifyWelcome email =
  Mailer.send email "Welcome to Tsukuyomi"

pub fn testWelcome : Unit -> Unit
pub fn testWelcome () =
  notifyWelcome "alice@example.com"
    |> Effect.provide NoopMailer
```

## Scoped Layers (`scoped layer`)

When a dependency holds a resource that must be released (a socket, file handle, or session), use `scoped layer` with `acquire`, `release`, and `make`:

```tky
pub capability Ledger {
  record : Int -> Unit ! Never
}

fn openSession : Unit -> String with { Io }
fn openSession () =
  let _ = @io.println "opened ledger session"
  "ledger-1"

pub scoped layer LiveLedger : Ledger with { Io } = {
  acquire = openSession (),
  release = \session -> @io.println ("closed " ++ session),
  make = \session -> {
    record = \amt -> @io.println (session ++ ": " ++ @int.toString amt)
  }
}
```

The compiler guarantees `release` executes in strict LIFO order when the providing scope exits, whether normally, via `raise`, or via fiber interruption.

## Composing Layers

Use `Layer.provideMerge` to combine layers cleanly without collapsing required capabilities. Under `--release`, single-implementation layers are statically resolved and inlined.

## The 12 Built-In Capabilities

| Capability | Purpose |
| --- | --- |
| `Io` | Standard input/output (`@io`) |
| `Clock` | Wall-clock and monotonic time |
| `Fs` | Filesystem operations (`@fs`) |
| `Env` | Environment variables and CLI arguments (`@env`) |
| `Proc` | Child processes and exit codes (`@proc`) |
| `Random` | Deterministic/swappable PRNG (`SeededLayer` supported) |
| `PlatformRandom` | Direct OS cryptographic entropy (standard providers only) |
| `Async` | Stackless fibers and parallel array execution (`@fiber`, `@array.parallel*`) |
| `Mut` | Observable local mutation (`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`) |
| `RtStats` | Perceus allocation statistics inspection |
| `Test` | Test assertion hooks (`@test`) |
| `Ffi` | Foreign function interface invocations |

## Common Pitfalls

- `pub fn main () = ...` runs at the application edge where standard runtime capabilities are provided; helper functions must declare `with { ... }` explicitly.
- Keep `Random` injectable for testable logic; reserve `PlatformRandom` for cryptographic keys and tokens.

## Next Steps

- [Resource Safety (`Scope`) & Algebraic Handlers](scopes-and-handlers.md) — fine-grained cleanup and one-shot `handle`.
- [Testing](../guides/testing.md) — swap live layers for deterministic test doubles.
