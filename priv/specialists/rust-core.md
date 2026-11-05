---
id: rust-core
version: 1
origin: "official Rust documentation (doc.rust-lang.org/book, /cargo, /rustdoc; docs.rs/tokio, docs.rs/criterion; github.com/taiki-e/cargo-llvm-cov, consulted 2026-11-03), plus affaan-m/everything-claude-code skills/rust-testing/SKILL.md @b38be6a7f635 (MIT) — three ECC errors (a doctest mixing TOML and JSON in the same function; `criterion::black_box`, already superseded by `std::hint::black_box`; a Criterion pin at 0.5 without checking the published version) were not followed"
license: "public Rust/crates.io documentation; cross-cutting themes MIT (everything-claude-code)"
reviewed: 2026-11-03
remove-when: "no active project uses Rust, or the per-version metric shows no gain over 10 tasks"
proof: "cargo test and cargo clippy --all-targets -- -D warnings"
labels: rust
---

## Integration test organization

Each file in `tests/` is compiled as its own separate crate — doc.rust-lang.org/book
ch11-03 (2026-11-03): "each file in the tests directory is compiled as its own separate
crate". A shared helper placed directly in `tests/helper.rs` shows up in the report as its
own SUITE, with no test inside. Put it in a SUBDIRECTORY, `tests/common/mod.rs`: the same
page confirms that "files in subdirectories of the tests directory don't get compiled as
separate crates or have sections in the test output" — that is the convention that avoids
this.

## Clippy and the default target selection

`cargo clippy` inherits the default target selection of `cargo check`: library and binaries
only — doc.rust-lang.org/cargo, `cargo-check` page (2026-11-03). `--all-targets` is
equivalent to `--lib --bins --tests --benches --examples` (same documentation, `cargo-build`
page, 2026-11-03). Without that flag, code in `tests/` and `benches/` never goes through the
lint, even with `-D warnings` locking down everything that WAS checked.

## Benchmark with Criterion

The `[[bench]]` in `Cargo.toml` needs `harness = false` — Criterion book, "Getting Started"
(2026-11-03): without it, cargo's default harness conflicts with Criterion's own runner.
`criterion::black_box` is DEPRECATED — docs.rs/criterion, `fn.black_box` (2026-11-03): "use
std::hint::black_box() instead". Confirm the Criterion version before fixing any pin: the
historical documentation cites `0.3`/`0.5`, but the one published on docs.rs on 2026-11-03
is already `0.8.x` — an old pin locks onto an API the crate has already superseded.

## Coverage with cargo-llvm-cov

The failure threshold is `--fail-under-lines` — `taiki-e/cargo-llvm-cov` README (2026-11-03);
there are three similar flags (`--fail-under-regions`, `--fail-under-functions`,
`--fail-under-file-lines`) that measure something else, so check the name before repeating it
from memory. The same README says doctests are OUT of coverage by default, "because
nightly-only features are required to make coverage work for doc tests" — a function
exercised only by a doctest shows up as untested.

## Async test with Tokio

`#[tokio::test(start_paused = true)]` requires the `test-util` feature enabled in
`Cargo.toml` — docs.rs/tokio, `attr.test` (2026-11-03): "start_paused requires the test-util
feature to be enabled". Without it, the macro fails to COMPILE, not silently.

## should_panic

`#[should_panic]` without `expected` passes on ANY panic — doc.rust-lang.org/book ch11-01
(2026-11-03): "a should_panic test would pass even if the test panics for a different reason
from the one we were expecting". Use `expected = "<message fragment>"` whenever the function
has more than one way to panic; without it the test only proves that something broke.

## Do not recommend

- A doctest that mixes TOML and JSON syntax in the same function: each rustdoc code block is
  compiled and RUN as a test — an example with the wrong input format fails even when the
  function is correct.
- Pinning `criterion` to an old version without checking docs.rs first — see above.
