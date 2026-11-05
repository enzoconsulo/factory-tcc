---
id: go-core
version: 1
origin: "official Go documentation (go.dev/doc/go1.22, pkg.go.dev/testing, pkg.go.dev/cmd/go, consulted 2026-11-03), plus affaan-m/everything-claude-code skills/golang-testing/SKILL.md @b38be6a7 (MIT) — four ECC points (the `tt := tt` idiom without conditioning on the version; coverage exclusion with `-tags=!generate`; `TestUser` with shared-state subtests next to `t.Parallel()`; golden files with an `-update` flag) were not followed"
license: "public Go documentation; cross-cutting themes MIT (everything-claude-code)"
reviewed: 2026-11-03
remove-when: "no active project uses Go, or the per-version metric shows no gain over 10 tasks"
proof: "go test ./... and go vet ./..."
labels: go
---

## Table tests and the loop variable

- Since Go 1.22, each `for` iteration creates NEW variables — go.dev/doc/go1.22 (2026-11-03).
  The `tt := tt` idiom before `t.Run(tt.name, ...)` existed only to shield the closure from
  the SHARED variable of older versions; in a module whose `go.mod` is already at `go 1.22`+,
  that line is dead code — check the version before repeating the idiom.
- `t.Helper()` marks the calling function as a helper in the line report — pkg.go.dev/testing
  (2026-11-03): the printed file/line skips that function. Without it, a failure INSIDE the
  helper points to the helper's line, not to its caller — the diagnosis lies about where to
  investigate first.

## Cleanup and isolation

- `t.TempDir()` creates a unique directory per CALL, removed at the end of the test and its
  subtests — pkg.go.dev/testing (2026-11-03). Two calls in the same test give different
  directories; the second does not reuse what the first created.
- `t.Cleanup()` calls functions in "last registered, first called" order — pkg.go.dev/testing
  (2026-11-03). Depending on the reverse order (closing a connection before the file it
  references) breaks silently; register in the order the teardown needs to happen.

## Races and flaky tests

- `go test -race` only exists on the platforms `go` lists explicitly — pkg.go.dev/cmd/go
  (2026-11-03). Running on one of them with no race showing up does not prove absence of a
  race outside the list.
- `-count=n` runs each test/benchmark `n` times in the SAME invocation — pkg.go.dev/cmd/go
  (2026-11-03). With `-race` (`go test -race -count=10 ./...`), it forces an intermittent
  failure to appear: it may pass in isolation and only reveal itself under repetition with
  the detector.

## Fuzzing

- `go test -fuzz` requires a regex that matches EXACTLY one fuzz test, within ONE package —
  pkg.go.dev/cmd/go (2026-11-03): "cannot use -fuzz flag with multiple packages". `./...` as
  the package fails; point at the specific package (`go test -fuzz=FuzzParse ./pkg/parser`).
- `f.Fuzz` must not call methods of `*testing.F` (only `Failed`/`Name` are valid) nor change
  the fuzzing engine's data — pkg.go.dev/testing (2026-11-03). Use `*testing.T`, the
  closure's first argument, to log and fail.

## Benchmark

- `b.Loop()` only exists from Go 1.24.0 — pkg.go.dev/testing (2026-11-03). In a module with
  an earlier `go.mod`, use the classic loop `for i := 0; i < b.N; i++`; the documentation
  says a benchmark uses `Loop` OR the `b.N` loop, never both.

## Do not recommend

- Excluding generated code from coverage with `-tags=!generate`: it matches no flag of
  `go test`/`go tool cover`. Use `//go:build !generate` in the generated file, or filter
  afterwards with `go tool cover -func`.
- `tt := tt` without checking `go.mod`: in a project already on Go 1.22+, it is dead code
  that only confuses.
