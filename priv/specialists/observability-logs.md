---
id: observability-logs
version: 1
origin: "distilled from wshobson/agents plugins/python-development/skills/python-observability/SKILL.md and plugins/observability-monitoring/skills/distributed-tracing/SKILL.md @4bde3168b43c0655c4d00ea2726e631719908a6d (MIT), generalised from Python; facts checked against W3C Trace Context, the OpenTelemetry Logs Data Model and the Prometheus naming and instrumentation guides, consulted 2026-11-09. Source corrected, not copied: a custom X-Correlation-ID header where W3C traceparent is the standard, a correlation id passed by hand into every call, user_id and error_message=str(e) written into log fields without a word on personal data, and a trace id logged in one example only."
license: "MIT (wshobson/agents); W3C, OpenTelemetry and Prometheus facts, no text copied"
reviewed: 2026-11-09
remove-when: "a request through the service shows no difference in log shape, trace id, redaction and metric labels against the generic role, or the factory stops generating services that log"
proof: "one request with a traceparent header: every log line of it is one JSON object carrying that trace_id, the outbound call forwards it, no secret in the output; /metrics labels use the route template"
labels: observability-logs
---

## Log lines

- One JSON object per line, from one logger module: `timestamp`, `level`, `message` and the
  fields a query needs (`method`, `route`, `status`, `duration_ms`). No `console.log` with
  string concatenation outside that module: a sentence cannot be filtered.
- Errors keep their parts as fields (`error.type`, `error.message`, `error.stack`), never
  `String(err)`. OpenTelemetry severity bands: DEBUG 5-8, INFO 9-12, WARN 13-16, ERROR 17-20,
  FATAL 21-24; ERROR means an unexpected failure. A wrong password or a 404 is the caller's
  mistake: INFO or WARN, or the pager learns to be ignored.
- Never log a secret or personal data: passwords, tokens, `Authorization` and `Cookie` headers,
  card numbers, e-mail addresses. Log the internal id (`customer_id`) instead, and redact
  before the line is built, not after.
- `uncaughtException` and `unhandledRejection` handlers log at FATAL with the stack and then
  exit: a process in an unknown state must not keep serving.

## Correlation

- The standard is W3C Trace Context, not a made-up header:
  `traceparent: 00-<32 hex trace-id>-<16 hex parent-id>-<2 hex flags>`, lowercase. An all-zero
  trace-id or parent-id is invalid and must be ignored (start a new trace). Read the inbound
  header, validate it, generate one when absent or invalid.
- Every log line of a request carries `trace_id` (and `span_id`). Keep it in request-scoped
  context (`AsyncLocalStorage` in Node, `contextvars` in Python) so the logger adds it by
  itself; an id passed through every signature is forgotten in the one function that fails.
- Calls to other services forward `traceparent` with the same trace-id and YOUR span id as the
  parent-id (a new child span, or the current one), never the caller's header as received.

## Metrics

- A label value comes from a bounded set: the route template (`/orders/:id`), never the raw
  URL; never a user id, e-mail, order id or trace id. Each distinct combination is a time
  series.
- Durations are a histogram with buckets (`_bucket{le="..."}` ending in `+Inf`), in seconds
  (`http_request_duration_seconds`); counters end in `_total`. An average hides the slow tail.
