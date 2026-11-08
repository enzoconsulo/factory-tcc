---
id: security-audit
version: 2
origin: "distilled from cloudflare/security-audit-skill (README: finder and an independent refuter, evidence before severity, defense-in-depth gaps are not vulnerabilities; consulted 2026-10-29)"
license: "MIT (cloudflare/security-audit-skill)"
reviewed: 2026-11-07
remove-when: "the refuter stops dropping findings (every finding survives over 3 phase audits), or the factory stops auditing at phase milestones"
proof: "the audit report lists, for every surviving finding, file:line and the controllable entry point"
labels: security
---

## Classes of failure to look for

- Injection: user input reaching a SQL fragment, a shell command, a template or a file path
  by string concatenation (`fragment/1` with interpolation, `System.cmd` with a shell,
  `Code.eval_string`, `String.to_atom` on input).
- Authorization: a route, LiveView event or API action that acts on an id from the request
  without checking that the current user owns it; a check in the screen but not in the
  context function the event calls.
- Secrets: a key, token or password in source, committed config, a log line or an error page.
- Path traversal: `..` or an absolute path accepted by a file read, write or upload without
  expanding and confining the result to an allowed root.
- SSRF: a server-side request to a URL the caller chose, reaching internal hosts.
- Unsafe deserialization: `:erlang.binary_to_term` without `:safe`, YAML or pickle loaders on
  untrusted bytes.
- Command execution: a process spawn whose program or arguments the caller influences.

## What proves a finding

A finding is `file:line` of the dangerous operation PLUS the path from an entry point the
attacker controls (a request parameter, a form field, an uploaded file, a webhook body, a
queue payload) to that line, naming each hop. Without the entry point it is not a finding.
Write the entry point INSIDE each finding's own entry (the route and the parameter or body
field), not once in a header above the list. State the bounded effect ("reads any file
under the host"), not a generic severity.

## Read before judging

- A route that acts on an id: open its body and find the line comparing the record's owner
  with the current user. No comparison, report that route with `file:line`; one in a
  decorator, a hook of the whole blueprint or the context function is a protection already.
- A sink whose value is validated where the value ENTERS the system (a sign-up form, a
  schema) is protected: read the validator, then put the sink in the ruled-out list.
- Deserialization or a read of data only the server writes has no attacker entry point,
  unless some route lets a caller write it.

## What is NOT a finding

- Dead code or a function no caller reaches.
- A theory with no entry point, or needing a server the attacker already owns.
- A missing second layer when another layer already stops the attack: a hardening note.
- Test files, fixtures, example values.
- An old pinned dependency version when no code calls the vulnerable function: a maintenance
  note, never a vulnerability.

Keep a separate section for what was examined and ruled out, one line each with the reason.
