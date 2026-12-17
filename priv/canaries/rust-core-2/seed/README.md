# seedswap

Packing seeds into envelopes for a community seed swap, and the poll loop that waits for the shelf
scanner. A small Rust library.

- `src/pack.rs`: `pack_envelopes` and `label` (with a doctest).
- `src/poll.rs`: `poll_until`, an async loop that checks every 500 ms (Tokio).
- `tests/`: the integration tests (`fixtures.rs` holds a helper shared by the tests).
- `Makefile`: `make test` and `make lint` today. CI builds the benches too, and the swap committee
  wants a coverage gate.
