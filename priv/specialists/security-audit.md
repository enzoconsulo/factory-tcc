---
id: security-audit
version: 1
origin: "distilled from cloudflare/security-audit-skill (README: finder and an independent refuter, evidence before severity, defense-in-depth gaps are not vulnerabilities; consulted 2026-10-29)"
license: "MIT (cloudflare/security-audit-skill)"
reviewed: 2026-10-29
remove-when: "the refuter stops dropping findings (every finding survives over 3 phase audits), or the factory stops auditing at phase milestones"
proof: "the audit report lists, for every surviving finding, file:line and the controllable entry point"
labels: security
---

## Classes of failure to look for

- Injection: user input reaching a SQL fragment, a shell command, a template, a file path
  or a query built by string concatenation (`fragment/1` with interpolation, `System.cmd` with
  a shell, `Code.eval_string`, `String.to_atom` on input).
- Authentication and authorization: a route, LiveView event or API action that acts on an id
  from the request without checking that the current user owns it; a check done in the screen
  but not in the context function the event calls.
- Secrets: a key, token or password in source, config committed to git, a log line or an
  error page.
- Path traversal: `..` or an absolute path accepted by a file read, write, upload or archive
  extraction, without expanding and confining the result to an allowed root.
- SSRF: a server-side request to a URL the caller chose, reaching loopback, link-local or
  internal hosts.
- Unsafe deserialization: `:erlang.binary_to_term` without `:safe` on untrusted bytes, YAML
  or pickle-like loaders.
- Command execution: any process spawn whose program or arguments the caller influences.

## What proves a finding

A finding is `file:line` of the dangerous operation PLUS the path from an entry point the
attacker controls (a request parameter, a form field, an uploaded file, a webhook body, a
queue payload) to that line, naming each hop. Without the entry point it is not a finding.
State the bounded effect, for example "reads any file under the host", not a generic severity.

## What is NOT a finding

- Dead code or a function no caller reaches.
- A theory with no entry point, or one needing the attacker to already own the server.
- A missing second layer when another layer already stops the attack: record it as a hardening
  note, not as a vulnerability.
- Test files, fixtures and documented example values.
- A style or dependency-version complaint with no reachable vulnerable call.
