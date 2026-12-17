---
id: web-security-owasp
version: 1
origin: "distilled from affaan-m/everything-claude-code .agents/skills/security-review/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b (MIT, Copyright 2026 Affaan Mustafa), restructured by the OWASP Top 10:2025 categories (top10.owasp.org/2025, consulted 2026-11-08). The licence of the OWASP Cheat Sheets was NOT confirmed, so they are cited only as facts, with no text copied. Dropped: the Solana and Supabase sections. Source errors corrected: `unsafe-eval`/`unsafe-inline` in the CSP, SameSite=Strict on every cookie, an upload checked only by client MIME type, authorization trusting a `requesterId` argument, an in-memory rate limiter, and `error.errors` in Zod."
license: "MIT (everything-claude-code); OWASP Top 10 category names as facts, no OWASP text copied"
reviewed: 2026-11-08
remove-when: "a security-audit at the phase milestone finds the same classes of flaw with or without this entry, or the factory stops generating web back ends"
proof: "curl -i shows the cookie attributes and the CSP header; a forged id answers 404; an upload with a .png name and HTML content is refused"
labels: owasp
---

Written for the code being WRITTEN; the milestone audit (`security-audit`) reads finished code.

## A01 Broken access control

- Check ownership on the server for every object id, from the session user. An id, role or
  `requesterId` taken from the body, query or a function argument is attacker input.
  Deny by default; another owner's object answers `404`.

## A02 Security misconfiguration

- Send a CSP with no `'unsafe-inline'` and no `'unsafe-eval'` (they cancel it): move scripts
  and styles out of the page or use nonces. Add `X-Content-Type-Options: nosniff`, HSTS
  and `frame-ancestors`. Never `Access-Control-Allow-Origin: *` with credentials. No stack
  traces in responses.

## A03 Supply chain

- Commit the lockfile, install with `npm ci`. Read the `npm audit` report before `npm audit fix`,
  which can break the build.

## A04 Cryptographic failures

- Secrets come from the environment and the process refuses to start without them: no
  `|| "dev-secret"` fallback. Tokens and session ids come from a CSPRNG (`crypto.randomBytes`),
  never `Math.random` or the clock.
- Hash passwords with scrypt, argon2id or bcrypt, never a bare SHA; compare secrets with
  `crypto.timingSafeEqual`, not `===`.

## A05 Injection

- Parameterise queries (values travel apart from the SQL text); never build SQL or shell
  commands by concatenation. Escape output for its context, every time. Rich HTML goes through an allowlist sanitizer. React escapes text, not `dangerouslySetInnerHTML` or a
  `javascript:` URL.

## A06 Insecure design

- Throttle login and costly endpoints per account AND per IP, in a store shared between
  instances (a counter in memory is per process). Past the limit: `429`.
- Uploads: cap the size, check the CONTENT (magic bytes), since the browser's MIME type and
  the filename are the client's word; store under a generated name outside the web root.

## A07 Authentication failures

- Session cookie: `HttpOnly; Secure; SameSite=Lax` (Strict on every cookie drops the session
  on a link arriving from another site). New session id at login, destroyed on the server at
  logout. Same message and status for unknown user and wrong password.
- SameSite is not the whole CSRF defence: a state-changing request also needs a token or an
  `Origin` check.

## A09 and A10 Logging, exceptional conditions

- Log logins, denials and failures: who (member id or e-mail), client address, outcome. A session
  id, token, cookie or password never enters a log line; log a request's fields, never the whole
  object or its headers.
- An error handler that writes the error or its stack into the page leaks: log it, answer a
  generic page. Check the starter's own catch-all first.
- Fail closed: an error inside an authorization check denies. Bad input is a `4xx`, not
  `500`.
