# `std/ai`

Effect-typed language-model and structured-decision abstractions with schema-validated JSON output decoding.

## Key API

- Types & errors: `AiError`, `DecisionError`, `DecisionErrorKind`, `DecisionErrorInfo`, `ChatRole`, `ChatMessage`
- Capability: `LanguageModel`
- Message builders: `systemMsg`, `userMsg`, `assistantMsg`, `toolMsg`, `roleToString`
- Decoding: `decodeStructuredJson`
