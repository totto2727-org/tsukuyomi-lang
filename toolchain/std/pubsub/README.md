# `std/pubsub`

Typed publish-subscribe broadcast channels for structured `Fiber` concurrency with bounded, sliding, and dropping backpressure strategies.

## Key API

- Types: `PubSub a`, `Subscription a`, `PublishResult`
- Constructors (`Async, Mut`): `make`, `withStrategy`, `bounded`, `sliding`, `dropping`
- Inspection & publishing: `strategy`, `capacity`, `publishWithReport`
