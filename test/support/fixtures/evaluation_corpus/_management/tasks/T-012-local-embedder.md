---
id: T-012
title: Local embedder inside the BEAM
status: blocked
---

## Goal

Embed history chunks with Bumblebee + EXLA, inside Elixir, without an external service.

## Execution notes

On this Windows machine `mix deps.compile exla` stops with "no precompiled XLA archive
available for this target", and building XLA from source is out of scope. The adapter stays
behind an opt-in flag.

A trial on Linux embedding 1000 chunks was aborted after more than 9 minutes of wall time,
so the local model is not viable for the real corpus either.
