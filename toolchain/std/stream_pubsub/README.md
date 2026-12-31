# `std/stream_pubsub` (`@stream_pubsub`)

Adapters bridging `std/pubsub` (`StrategyQueue` and `Subscription`) into `std/stream` `PullStream` pipelines without making `std/stream` depend on `std/pubsub` or `std/parallelism`.

## Key API

- `fromQueue`: adapt a bounded `StrategyQueue a` into a `PullStream a e`
- `fromSubscription`: adapt a scoped `Subscription a` into a `PullStream a e`
- `switchMap`: cancellation-aware latest-wins `PullStream` over a `StrategyQueue a`
