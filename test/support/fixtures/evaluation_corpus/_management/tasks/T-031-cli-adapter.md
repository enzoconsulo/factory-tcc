---
id: T-031
title: Claude CLI adapter
status: done
---

## Execution notes

The first version passed every test built on fabricated events, yet failed against the real
binary: `--verbose` was missing, and without it `--output-format stream-json` prints nothing.
From then on the adapter is also checked against a recorded real session.

A bare call to `claude` sat idle for a few seconds because stdin stayed open: the CLI was
waiting for input that never comes. Stdin is now closed (or fed from a file) on every call.
