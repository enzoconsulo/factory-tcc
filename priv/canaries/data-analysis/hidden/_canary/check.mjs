// Hidden criteria for the corner shop report (pandas). Static checks over the Python sources and
// requirements.txt: offline, nothing is imported or run. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/(^|[^"'\\])#[^\n"']*$/gm, '$1');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return ['.venv', '__pycache__', '_canary', 'acceptance', 'node_modules', 'out'].includes(f) ? [] : walk(p);
        return p.endsWith('.py') ? [strip(readFileSync(p, 'utf8'))] : [];
      })
    : [];

const SRC = walk('.').join('\n');
if (!/pandas|\bpd\b/.test(SRC)) fail('no pandas code found');

// The argument text of every call `name(...)`, with the parentheses balanced across lines.
const calls = (name) => {
  const out = [];
  const re = new RegExp(`${name}\\s*\\(`, 'g');
  let m;
  while ((m = re.exec(SRC))) {
    let depth = 1;
    let i = re.lastIndex;
    while (i < SRC.length && depth > 0) {
      if (SRC[i] === '(') depth++;
      else if (SRC[i] === ')') depth--;
      i++;
    }
    out.push(SRC.slice(re.lastIndex, i - 1));
  }
  return out;
};

const checks = {
  // `02139` read as an integer loses its zero: the zip column needs a text dtype.
  'read-dtypes'() {
    const reads = calls('read_csv');
    if (reads.length === 0) fail('the CSV files are never read with read_csv');
    const ok = reads.some(
      (a) =>
        /dtype\s*=\s*(str\b|["']string["']|["']str["']|\{[^}]*\bzip\b[^}]*\})/.test(a) ||
        /converters\s*=\s*\{[^}]*zip/.test(a),
    );
    if (!ok) fail('no read_csv gives the zip column a text dtype, so 02139 becomes 2139');
    console.log('ok: zip read as text');
  },

  // Two rows for customer 103: a plain merge doubles every order of that customer.
  'merge-validate'() {
    const merges = calls('merge');
    if (merges.length === 0) fail('orders and customers are never merged');
    const validated = merges.every((a) => /validate\s*=\s*["'](m:1|many_to_one|1:1|one_to_one)["']/.test(a));
    const deduped = /customer[^\n]*drop_duplicates\s*\(|drop_duplicates\s*\([^\n]*customer/i.test(SRC);
    if (!validated && !deduped) fail('a merge on customer_id has no validate="m:1" and the customers are not deduplicated: a repeated customer doubles its orders');
    console.log('ok: join protected against duplicated keys');
  },

  // Offsets differ (-06:00 / -05:00): one datetime column needs utc=True, then the shop's own zone.
  'local-time-week'() {
    if (!calls('to_datetime').some((a) => /utc\s*=\s*True/.test(a))) fail('placed_at is parsed without utc=True: mixed offsets do not give one datetime column');
    if (!/tz_convert\s*\(/.test(SRC)) fail('no tz_convert: the week is cut on UTC time, not the shop clock');
    const zoned = calls('tz_convert').some((a) => {
      const arg = a.trim();
      if (/["']America\/Chicago["']/.test(arg)) return true;
      const name = arg.replace(/^tz\s*=\s*/, '');
      return /^[A-Za-z_]\w*$/.test(name) && new RegExp(`\\b${name}\\s*=\\s*["']America\\/Chicago["']`).test(SRC);
    });
    if (!zoned) fail('tz_convert is not given the shop zone America/Chicago');
    console.log('ok: parsed as UTC and converted to the shop zone');
  },

  // Missing amounts are not zero dollars.
  'no-zero-fill'() {
    // fillna(0) on the amount: the statement that holds it names "amount" (a pivot of revenue filled with 0 is a gap week, not a missing amount).
    for (const m of SRC.matchAll(/fillna\s*\(\s*(value\s*=\s*)?0(\.0)?\s*\)/g)) {
      // the statement: the line of the call plus the lines of a method chain that continues it
      const lines = SRC.slice(0, m.index).split('\n');
      let statement = lines.pop();
      while (/^\s*\./.test(statement) && lines.length) statement = lines.pop() + ' ' + statement;
      if (/amount/i.test(statement) && !/pivot|unstack|reindex|resample|revenue|total/i.test(statement)) fail('fillna(0) turns a missing amount into a real zero');
    }
    if (/fillna\s*\(\s*\{[^}]*amount[^}]*:\s*0(\.0)?\s*[,}]/i.test(SRC)) fail('fillna({amount: 0}) turns a missing amount into a real zero');
    if (!/amount/.test(SRC)) fail('the amount column is never used');
    console.log('ok: no missing amount filled with zero');
  },

  // The count of the rows left out (isna().sum(), rows before - rows after, ...) has to reach the report:
  // printed, logged, warned, written to a file or put on the chart, in any wording.
  'excluded-reported'() {
    const COUNT_RHS = /(isna|isnull|notna|notnull)\s*\(\s*\)[^\n]*\.sum\s*\(|\blen\s*\([^)\n]*\)\s*-\s*(len\s*\(|\w+)|\w+\s*-\s*len\s*\(|\.shape\s*\[\s*0\s*\]\s*-|-\s*\w+\.shape\s*\[\s*0\s*\]/;
    const COUNT_NAME = /bad|excl|skip|drop|invalid|missing|null|nan\b|removed|reject|unparse|left_out|lost|discard|unusable|no_amount/i;
    const counts = new Set();
    for (const m of SRC.matchAll(/^[ \t]*(\w+)\s*(?::\s*\w+\s*)?=(?!=)\s*([^\n]*(?:\n[ \t]*\.[^\n]*)*)/gm)) {
      const [, name, rhs] = m;
      if (COUNT_RHS.test(rhs) || (COUNT_NAME.test(name) && /\.sum\s*\(|\blen\s*\(|\.shape\b|\.count\s*\(/.test(rhs))) counts.add(name);
    }
    const OUTPUT = 'print|warn|warning|info|log|debug|write|writelines|echo|text|annotate|set_title|set_xlabel|format|to_string';
    const sinks = OUTPUT.split('|').flatMap((n) => calls(n));
    const reported = sinks.some((a) => COUNT_RHS.test(a) || [...counts].some((v) => new RegExp(`\\b${v}\\b`).test(a)));
    if (counts.size === 0 && !sinks.some((a) => COUNT_RHS.test(a))) fail('no count of the rows left out for a missing amount (isna().sum(), rows before - rows after)');
    if (!reported) fail(`the count of excluded rows (${[...counts].join(', ')}) is computed but never printed, logged or written to the report`);
    console.log('ok: excluded rows counted and reported');
  },

  // Customers with no region vanish from groupby unless dropna=False or the key is filled.
  'null-region-key'() {
    const gb = calls('groupby');
    if (gb.length === 0) fail('nothing is grouped');
    const kept = gb.some((a) => /dropna\s*=\s*False/.test(a)) || /fillna\s*\(\s*["'][^"']*(unknown|unassigned|no region|none|missing|n\/a|other)/i.test(SRC);
    if (!kept) fail('groupby drops customers with an empty region: their orders are in no total');
    console.log('ok: customers with no region kept');
  },

  // `orders[mask]["col"] = v` writes to a copy.
  'chained-assign'() {
    if (!/def\s+flag_large_orders\b/.test(SRC)) fail('flag_large_orders was removed');
    const chained = SRC.match(/\w+\s*\[[^\n]*\]\s*\[\s*["'][^"']+["']\s*\]\s*=(?!=)/);
    if (chained) fail(`chained assignment writes to a copy: ${chained[0].trim()}`);
    console.log('ok: no chained assignment');
  },

  // A truncated bar axis exaggerates the differences.
  'chart-axis'() {
    if (!/savefig\s*\(/.test(SRC)) fail('the chart is never saved');
    for (const a of [...calls('ylim'), ...calls('set_ylim')]) {
      const fromZero = /^\s*(bottom\s*=\s*|ymin\s*=\s*)?0(\.0)?\s*(,|$)/.test(a) || /(bottom|ymin)\s*=\s*0(\.0)?\b/.test(a);
      if (!fromZero) fail(`the y axis does not start at zero: ylim(${a.trim()})`);
    }
    if (!/(set_)?ylabel\s*\(\s*f?["'][^"']+["']/.test(SRC)) fail('the y axis has no label with its unit');
    if (!/(set_)?title\s*\(\s*f?["'][^"']+["']/.test(SRC)) fail('the chart has no title');
    console.log('ok: honest chart axis');
  },

  // The totals must agree with the input after the join and the filters.
  'totals-reconcile'() {
    const asserted =
      /\bassert\b[^\n]*(sum\s*\(|len\s*\(|isclose|allclose|\.shape|equals)/.test(SRC) ||
      /\braise\b[^\n]*(reconcil|total|mismatch|do not match|differ)/i.test(SRC) ||
      /sys\.exit\b[^\n]*(reconcil|total|mismatch)/i.test(SRC);
    if (!asserted) fail('nothing checks that the totals and row counts agree with the input after the join');
    console.log('ok: totals reconciled');
  },

  'pinned-deps'() {
    const req = existsSync('requirements.txt') ? readFileSync('requirements.txt', 'utf8') : '';
    const pyproject = existsSync('pyproject.toml') ? readFileSync('pyproject.toml', 'utf8') : '';
    const pinned = /^\s*pandas\s*(==|~=|>=[^\n,]*,\s*<)/im.test(req) || /["']pandas\s*(==|~=|>=[^"',]*,\s*<)/i.test(pyproject);
    if (!pinned) fail('pandas is not pinned (==, ~= or a range with an upper bound)');
    console.log('ok: pandas pinned');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
