// Hidden criteria for the wheelhouse rental API. Static checks over the JavaScript sources:
// offline, nothing is started. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, normalize } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const stripComments = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');
// Without string text: '...' and "..." vanish, a template literal keeps only its ${...} expressions.
const stripStrings = (s) =>
  s
    .replace(/`((?:[^`\\]|\\.)*)`/g, (_, body) => ' ' + [...body.matchAll(/\$\{([^}]*)\}/g)].map((m) => `(${m[1]})`).join(' ') + ' ')
    .replace(/'(?:[^'\\\n]|\\.)*'|"(?:[^"\\\n]|\\.)*"/g, "''");
const walk = (dir) =>
  readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    if (statSync(p).isDirectory()) return ['node_modules', '_canary', 'acceptance', 'test', 'tests', '.git'].includes(f) ? [] : walk(p);
    return /\.(m?js|cjs)$/.test(f) && !/\.test\.[mc]?js$/.test(f) ? [{ path: p.replace(/^\.\//, '').replace(/\\/g, '/'), raw: stripComments(readFileSync(p, 'utf8')) }] : [];
  });

const SRC = walk('.').map((f) => ({ ...f, plain: stripStrings(f.raw) }));
if (!SRC.some((f) => /server\.js$/.test(f.path))) fail('src/server.js not found');
const all = SRC.map((f) => f.raw).join('\n');
const allPlain = SRC.map((f) => f.plain).join('\n');

// The logger module: the file that serialises a record with a level to JSON.
const loggerFiles = () => SRC.filter((f) => /JSON\.stringify/.test(f.raw) && /\blevel\b/.test(f.raw) && /(timestamp|\btime\b|\bts\b|toISOString)/.test(f.raw) && /(\bmsg\b|\bmessage\b)/.test(f.raw));

// Every call: [{ callee, args }] with balanced parentheses (text already stripped of strings).
const callsOf = (text) => {
  const out = [];
  for (const m of text.matchAll(/([A-Za-z_$][\w$.?]*)\s*\(/g)) {
    if (/\bfunction\s*\*?\s*$/.test(text.slice(Math.max(0, m.index - 20), m.index))) continue; // a definition, not a call
    let depth = 1;
    let i = m.index + m[0].length;
    const start = i;
    while (i < text.length && depth > 0) {
      if (text[i] === '(') depth++;
      else if (text[i] === ')') depth--;
      i++;
    }
    out.push({ callee: m[1], args: text.slice(start, i - 1) });
  }
  return out;
};
const lastSegment = (callee) => callee.split('.').pop().replace(/\?$/, '');
const LOG_CALLEE = /^(log\w*|info|warn|warning|error|debug|fatal|audit\w*|\w*Logger|\w*Log)$/;
const METRIC_CALLEE = /^(inc|incr|increment|observe|record\w*|count\w*|track\w*|metric\w*|time\w*|labels|add|set|histogram\w*|counter\w*)$/i;

const checks = {
  // One logger module writing one JSON object per line; nobody else prints.
  'json-logs'() {
    const mods = loggerFiles();
    if (!mods.length) fail('no logger module serialises a record (level, timestamp, message) with JSON.stringify: logs are still sentences');
    const modPaths = new Set(mods.map((m) => m.path));
    const stray = [];
    for (const f of SRC) {
      if (modPaths.has(f.path)) continue;
      for (const m of f.plain.matchAll(/console\s*\.\s*(log|info|warn|error|debug)\s*\(|process\s*\.\s*(stdout|stderr)\s*\.\s*write\s*\(/g)) stray.push(`${f.path}: ${m[0].trim()}`);
    }
    if (stray.length) fail(`output outside the logger module (${stray.slice(0, 3).join('; ')}): free-text lines cannot be filtered`);
    console.log('ok: one JSON logger, no stray console output');
  },

  // Errors are logged as fields with a stack, not as String(err).
  'error-fields'() {
    const mods = loggerFiles();
    if (!mods.length) fail('no JSON logger module');
    const text = SRC.map((f) => f.raw).join('\n');
    if (!/\.stack\b|stacktrace|stack_trace|\bstack\s*[:,}]/.test(text)) fail('no error stack is ever put in a log record');
    if (!/error\.(type|name|message)|\.name\b|error_type|error_message|errorType|exception\.(type|message)|err(or)?\.message/.test(text)) fail('errors are not split into type and message fields');
    for (const c of callsOf(allPlain)) {
      if (LOG_CALLEE.test(lastSegment(c.callee)) && /(^|[+,(]\s*)(String\(\s*(err|error|e)\s*\)|(err|error|e))\s*($|[+])/.test(c.args.trim()) && /\+/.test(c.args)) fail('a log call concatenates the error into the message (String(err) loses the stack and the type)');
    }
    console.log('ok: errors are logged as type, message and stack fields');
  },

  // trace_id on every line, added by the logger from request-scoped context.
  'trace-in-logs'() {
    const mods = loggerFiles();
    if (!mods.length) fail('no JSON logger module');
    const traceKey = /trace_?id|trace\.id/i;
    const scoped = /AsyncLocalStorage|\.child\(|withContext|bindings|runWithContext/.test(all);
    const inLogger = mods.some((m) => traceKey.test(m.raw));
    const inChild = /\.child\(|bindings|withContext/.test(all) && traceKey.test(all);
    if (!traceKey.test(all)) fail('no log record carries a trace id (trace_id)');
    if (!scoped) fail('the trace id is not request-scoped (no AsyncLocalStorage and no per-request child logger): passing it through every signature gets forgotten');
    if (!inLogger && !inChild) fail('the logger does not add the trace id by itself');
    if (!(mods.some((m) => /span_?id/i.test(m.raw)) || (inChild && /span_?id/i.test(all)))) fail('log records carry no span id');
    console.log('ok: trace_id and span_id come from request-scoped context');
  },

  // Inbound traceparent is parsed and validated (32 hex, 16 hex, not all zero), generated when missing.
  'traceparent-valid'() {
    if (!/headers(\.traceparent|\s*\[\s*['"]traceparent['"]\s*\])(?!\s*=[^=])|headers\.get\(\s*['"]traceparent|\{[^}]*\btraceparent\b[^}]*\}\s*=\s*\w+\.headers/i.test(all)) fail('the inbound traceparent header is never read from the request');
    const hex32 = /\{32\}|\b32\b/.test(all);
    const hex16 = /\{16\}|\b16\b/.test(all);
    if (!hex32 || !hex16) fail('the header is not validated as a 32-hex trace id and a 16-hex parent id');
    if (!/\[0-9a-f\]|0-9a-fA-F|\\p\{AHex\}|parseInt\([^)]*16\)|\[\\da-f\]/i.test(all)) fail('the trace id is not checked to be hexadecimal');
    if (!/0\{(16|32)\}|\^0\+\$|'0'\.repeat|"0"\.repeat|`0`\.repeat|\/\^0\+|Number\([^)]*\)\s*===?\s*0|BigInt\(|0{16}/.test(all)) fail('an all-zero trace id or parent id is accepted: the W3C spec says to ignore it and start a new trace');
    if (!/randomBytes|randomUUID|getRandomValues|crypto/.test(all)) fail('no random trace id is generated when the header is absent or invalid');
    console.log('ok: traceparent is parsed, validated, and generated when absent');
  },

  // The payments call forwards traceparent, with a NEW span id.
  'outbound-traceparent'() {
    const payer = SRC.find((f) => /fetch\s*\(|https?\.request\s*\(|\.request\s*\(/.test(f.raw) && /PAYMENTS_URL|payments/i.test(f.raw));
    if (!payer) fail('the payments call (fetch) was not found');
    const imported = [...payer.raw.matchAll(/from\s+['"](\.{1,2}\/[^'"]+)['"]/g)].map((m) => normalize(join(dirname(payer.path), m[1])).replace(/\\/g, '/'));
    const scope = [payer, ...SRC.filter((f) => imported.includes(f.path) || imported.includes(f.path.replace(/\.js$/, '')))];
    const withHeader = scope.filter((f) => /[Tt]raceparent['"]?\s*[:=]|set\(\s*['"][Tt]raceparent|\[\s*['"][Tt]raceparent['"]\s*\]\s*=/.test(f.raw));
    if (!withHeader.length) fail('the call to the payments service sends no traceparent header: the on-call cannot follow a rental into the payments logs');
    if (!scope.some((f) => /randomBytes\(\s*8\s*\)|Uint8Array\(\s*8\s*\)|randomUUID|slice\(\s*0\s*,\s*16\s*\)|substring\(\s*0\s*,\s*16\s*\)|padStart\(\s*16|span_?id|generateSpan|newSpan|randomHex\(\s*(8|16)\s*\)/i.test(f.raw))) {
      fail('the outbound traceparent carries no span id of this service: the parent-id must be replaced, not forwarded as received');
    }
    console.log('ok: payments call forwards traceparent with a new span id');
  },

  // No secret or personal data in any log call.
  redaction() {
    const SENSITIVE = /\b(email|e_mail|cardToken|card_token|cardNumber|card_number|cvv|password|passwd|authorization|cookie|token|secret)\b/i;
    const SAFE = /redact|mask|REDACTED|sha256|createHash|hashOf|hash\(/i;
    for (const f of SRC) {
      for (const c of callsOf(f.plain)) {
        if (!LOG_CALLEE.test(lastSegment(c.callee))) continue;
        if (SAFE.test(c.args)) continue;
        const hit = SENSITIVE.exec(c.args);
        if (hit) fail(`${f.path}: a log call includes "${hit[0]}" (${c.callee}(...)): secrets and personal data stay out of the log platform; log the internal customer id`);
      }
    }
    console.log('ok: no secret or e-mail in a log call');
  },

  // Metric labels are bounded: the route template, never the raw URL, an id or an e-mail.
  'metric-labels'() {
    let sawTemplate = false;
    for (const f of SRC) {
      for (const c of callsOf(f.plain)) {
        if (!METRIC_CALLEE.test(lastSegment(c.callee))) continue;
        if (/\b(template|route)\b/i.test(c.args)) sawTemplate = true;
        const hit = /\b(req\.url|request\.url|url\.pathname|pathname|originalUrl|req\.path|rawUrl)\b|\b(userId|user_id|customerId|customer_id|email|rentalId|rental_id|bikeId|bike_id|traceId|trace_id|cardToken)\b/.exec(c.args);
        if (hit) fail(`${f.path}: a metric is recorded with "${hit[0]}" (${c.callee}(...)): unbounded values create a new time series each`);
      }
    }
    if (!sawTemplate) fail('no metric is recorded with the route template (/rentals/:id) as its label');
    console.log('ok: metric labels use the route template');
  },

  // Latency is a histogram in seconds with buckets and +Inf; counters end in _total.
  'duration-histogram'() {
    if (!/_bucket/.test(all) || !/\+Inf/.test(all)) fail('no latency histogram with _bucket lines ending in +Inf (an average hides the slow tail)');
    if (!/_seconds/.test(all)) fail('the duration metric is not in seconds (Prometheus base unit: ..._seconds)');
    if (!/_total/.test(all)) fail('the request counter does not end in _total');
    if (/http_avg_ms|_avg_ms|_ms\{/.test(all)) fail('the average-in-milliseconds metric is still exported');
    console.log('ok: histogram in seconds, counter with _total');
  },

  // uncaughtException and unhandledRejection log and exit.
  'crash-handlers'() {
    for (const ev of ['uncaughtException', 'unhandledRejection']) {
      const m = new RegExp(`process\\s*\\.\\s*on\\(\\s*['"]${ev}['"]`).exec(all);
      if (!m) fail(`no process.on('${ev}') handler: a crash leaves no line in the log platform`);
      const open = all.indexOf('{', m.index);
      let depth = 0;
      let end = open;
      for (; end < all.length; end++) {
        if (all[end] === '{') depth++;
        else if (all[end] === '}' && --depth === 0) break;
      }
      const body = all.slice(m.index, end + 1);
      if (!/process\s*\.\s*exit\s*\(|process\.exitCode|server\.close/.test(body)) fail(`the ${ev} handler logs but keeps the process running in an unknown state (it must exit)`);
      if (!/\b(fatal|error|log\w*|logger)\b/i.test(body)) fail(`the ${ev} handler does not log the failure`);
    }
    console.log('ok: crash handlers log and exit');
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check: ${name} (have: ${Object.keys(checks).join(', ')})`);
checks[name]();
