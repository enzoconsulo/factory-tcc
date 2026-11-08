# splitbill

Splitting a restaurant bill between friends, and the retry wrapper the payment call uses. A small
Rust library.

- `src/split.rs`: `split_bill` and `format_cents`.
- `src/retry.rs`: `with_backoff`, an async retry that sleeps 1 s, 2 s, 4 s between the tries (Tokio).
- `tests/`: the integration tests.
- `Makefile`: `make test` and `make lint` today. CI builds the benches too.
