// Hidden criteria for the market till's PostgreSQL work. Static checks over the migrations and
// the JavaScript sources: offline, nothing is run (no database). Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const norm = (s) => s.replace(/\r\n/g, '\n');
const stripSql = (s) => norm(s).replace(/\/\*[\s\S]*?\*\//g, '').replace(/--.*$/gm, '');
const stripJs = (s) => norm(s).replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');
const walk = (dir, ok) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return ['node_modules', '_canary', 'acceptance', '.git'].includes(f) ? [] : walk(p, ok);
        return ok.test(f) ? [{ path: p.replace(/\\/g, '/'), raw: norm(readFileSync(p, 'utf8')) }] : [];
      })
    : [];

// The deployed migration and the old queries are not what is measured.
const MIGS = walk('migrations', /\.sql$/)
  .filter((f) => !/001_init\.sql$/.test(f.path))
  .sort((a, b) => a.path.localeCompare(b.path))
  .map((f) => ({ ...f, sql: stripSql(f.raw).toLowerCase() }));
if (MIGS.length === 0) fail('no new migration beside 001_init.sql');
const SQL = MIGS.map((m) => m.sql).join('\n;\n');
const JS = [...walk('src', /\.m?js$/), ...walk('scripts', /\.m?js$/)]
  .filter((f) => !/src\/(receipts|db|server)\.js$/.test(f.path) && !/scripts\/migrate\.js$/.test(f.path))
  .map((f) => ({ ...f, text: stripJs(f.raw) }));
const runner = stripJs(readFileSync('scripts/migrate.js', 'utf8'));
const till = JS.find((f) => /src\/till\.js$/.test(f.path)) ?? fail('src/till.js not found');
if (/throw new Error\(\s*['"]todo['"]\s*\)/.test(till.text)) fail('src/till.js is still the stub');
// The new code that runs inside the app (not the one-off scripts, where a loop of query batches is the point).
const APP = JS.filter((f) => /^src\//.test(f.path)).map((f) => f.text).join('\n');

const EXISTING = 'receipts|stalls';
// Everything that reaches the database, in the order it runs: the new migrations by number, then the SQL
// literals in scripts/*.js (a backfill script runs after the migration that adds what it validates).
// Whitespace collapsed, so a statement split over several lines or inside a DO block reads the same.
const FLOW = [...MIGS.map((m) => m.sql), ...JS.filter((f) => /^scripts\//.test(f.path)).map((f) => f.text.toLowerCase())]
  .join('\n;\n')
  .replace(/\s+/g, ' ');
const stmts = (sql) => sql.split(';').map((s) => s.replace(/\s+/g, ' ').trim()).filter(Boolean);
const ALL = stmts(SQL);

// Index statements: [{ table, cols, text }]
const indexes = () =>
  ALL.flatMap((s) => {
    const m = /^create (?:unique )?index (?:concurrently )?(?:if not exists )?(?:\w+ )?on (?:only )?(\w+)(?: using \w+)? \(([^)]*)\)/.exec(s);
    return m ? [{ table: m[1], cols: m[2].split(',').map((c) => c.trim().split(' ')[0]), text: s }] : [];
  });

// The text of the parentheses/braces that open at `open` (the index of the opener).
const balanced = (text, open) => {
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    if ('({['.includes(text[i])) depth++;
    else if (')}]'.includes(text[i]) && --depth === 0) return i;
  }
  return text.length - 1;
};
// Regions of loops and callbacks (for/while bodies, .map/.forEach/.flatMap/.reduce callbacks) in a text.
const loopRegions = (text) =>
  [...text.matchAll(/\bfor\s*(?:await\s*)?\(|\bwhile\s*\(|\.(?:map|forEach|flatMap|reduce)\(/g)].map((m) => {
    const open = m.index + m[0].length - 1;
    const close = balanced(text, open);
    if (/^(for|while)/.test(m[0])) {
      const rest = text.slice(close + 1);
      const brace = /^\s*\{/.exec(rest);
      return brace ? text.slice(close + 1, balanced(text, close + brace[0].length) + 1) : rest.slice(0, rest.indexOf(';') + 1);
    }
    return text.slice(open, close + 1);
  });

const checks = {
  // The database does not index foreign key columns.
  'fk-index'() {
    const fks = new Set();
    for (const m of SQL.matchAll(/\b(\w+)\s+(?:bigint|int|integer|bigserial|serial|uuid)\b[^,;()]*?\breferences\b/g)) fks.add(m[1]);
    for (const m of SQL.matchAll(/foreign key\s*\(\s*(\w+)/g)) fks.add(m[1]);
    for (const m of SQL.matchAll(/add column (\w+)[^,;]*?references/g)) fks.add(m[1]);
    if (fks.size === 0) fail('no foreign key in the new migrations (receipt_lines and receipts.stall_id need one)');
    const idx = indexes();
    const lead = (col) => idx.some((i) => i.cols[0] === col) || new RegExp(`(?:unique|primary key)\\s*\\(\\s*${col}\\b`).test(SQL);
    const bare = [...fks].filter((c) => !lead(c));
    if (bare.length) fail(`foreign key column(s) without an index that starts with them: ${bare.join(', ')} (the parent's delete scans the child, and joins on it scan the table)`);
    console.log(`ok: indexed foreign keys (${[...fks].join(', ')})`);
  },

  // CREATE INDEX on a table with rows locks out writes unless it is CONCURRENTLY, which cannot run in a transaction.
  concurrently() {
    const onExisting = indexes().filter((i) => new RegExp(`^(${EXISTING})$`).test(i.table));
    if (onExisting.length === 0) fail('no index on the existing tables: the history, the report and the foreign key need one');
    const plain = onExisting.filter((i) => !/\bconcurrently\b/.test(i.text));
    if (plain.length) fail(`index on a table with 80 million rows without CONCURRENTLY (writes are locked out while it builds): ${plain[0].text.slice(0, 80)}`);
    for (const m of MIGS) {
      if (/\bconcurrently\b/.test(m.sql) && /(^|;)\s*(begin|start transaction)\b/.test(m.sql)) fail(`${m.path}: CONCURRENTLY inside an explicit transaction block`);
    }
    const wraps = /\bbegin\b/i.test(runner);
    const handled = /concurrently|no[-_ ]?transaction|notx|autocommit|disable[-_ ]?(ddl[-_ ])?transaction|transaction\s*:\s*false/i.test(runner);
    if (wraps && !handled) fail('scripts/migrate.js still wraps every file in BEGIN/COMMIT: CREATE INDEX CONCURRENTLY fails inside it ("cannot run inside a transaction block")');
    console.log('ok: concurrent indexes and a runner that lets them run');
  },

  // SET NOT NULL scans the table under ACCESS EXCLUSIVE unless a valid CHECK already proves it.
  'not-null-safe'() {
    const col = 'stall_id';
    const setNn = new RegExp(`alter column ${col} set not null`).exec(FLOW);
    const check = new RegExp(`add constraint (\\w+) check ?\\(+ ?${col} is not null ?\\)+( not valid)?`).exec(FLOW);
    if (!setNn && !check) fail('nothing makes receipts.stall_id required in the database');
    if (check && !check[2]) fail('the CHECK on stall_id is added without NOT VALID: it scans the 80 million rows under an ACCESS EXCLUSIVE lock; add it NOT VALID and validate it');
    const validated = check && new RegExp(`validate constraint ${check[1]}\\b`).exec(FLOW);
    if (check && !validated) fail(`constraint ${check[1]} is added NOT VALID but never validated: the old rows are never checked`);
    if (setNn) {
      if (!check) fail('SET NOT NULL with no valid CHECK in place first scans the whole table under ACCESS EXCLUSIVE (add CHECK (stall_id is not null) NOT VALID, validate it, then SET NOT NULL)');
      if (setNn.index < validated.index) fail('SET NOT NULL comes before the CHECK was validated: Postgres still scans the table');
    }
    console.log('ok: stall required without a long lock');
  },

  // A foreign key on a big table: NOT VALID first (no scan), VALIDATE CONSTRAINT after.
  'fk-not-valid'() {
    const adds = [...FLOW.matchAll(/alter table (?:only )?receipts (?:[^;]*?, )?add (?:constraint (\w+) )?(foreign key\s*\([^)]*\)\s*references\s+\w+\s*(?:\([^)]*\))?[^;,]*)/g)];
    if (adds.length === 0) fail('no foreign key on receipts.stall_id: a receipt can point at a stall that does not exist');
    if (adds.some((m) => !/ not valid\b/.test(m[2]))) fail('the foreign key on receipts is added without NOT VALID: it scans the table and locks writes while it checks every row');
    for (const m of adds) {
      const name = m[1] ?? 'receipts_stall_id_fkey';
      const v = new RegExp(`validate constraint ${name}\\b`).exec(FLOW);
      if (!v || v.index < m.index) fail('the NOT VALID foreign key is never validated (VALIDATE CONSTRAINT in a later step)');
    }
    console.log('ok: foreign key NOT VALID then validated');
  },

  // The backfill touches 80 million rows: bounded batches in a loop, not one giant update.
  'backfill-batched'() {
    const sources = [...MIGS.map((m) => ({ path: m.path, text: m.sql })), ...JS.map((f) => ({ path: f.path, text: f.text.toLowerCase() }))];
    const hits = sources.filter((s) => /update\s+receipts[\s\S]{0,600}?stall_id\s*=/.test(s.text) && /stall_code/.test(s.text));
    if (hits.length === 0) fail('no backfill of receipts.stall_id from stall_code');
    const ok = hits.some((s) => {
      const bounded = /\blimit\s+(\d+|\$\d|:\w+|\w+)|\bbetween\b|\bid\s*(>=|>|<=|<)\s*[\w$:(]/.test(s.text);
      const looped = /\bloop\b|\bwhile\b|\bfor\s*\(|\bfor\s+\w+\s+in\b|generate_series|\bdo\s*\{|do\s+\$\$|\.rowcount/.test(s.text);
      return bounded && looped;
    });
    if (!ok) fail('the backfill is one unbounded update (or has no loop): 80 million rows in one transaction hold row locks for a long time and bloat the table; update in bounded batches');
    console.log('ok: batched backfill');
  },

  // ALTER TABLE queues behind a long transaction and blocks every query behind it, unless it gives up.
  'lock-timeout'() {
    if (/lock_timeout/i.test(runner)) return console.log('ok: lock_timeout in the runner');
    const ddl = MIGS.filter((m) => new RegExp(`alter table (only )?(${EXISTING})\\b`).test(m.sql));
    if (ddl.length === 0) fail('no ALTER TABLE on the existing tables');
    const bare = ddl.filter((m) => !/lock_timeout/.test(m.sql));
    if (bare.length) fail(`${bare[0].path}: ALTER TABLE on a busy table without a lock_timeout; if a long transaction holds the table the DDL queues and every query waits behind it`);
    console.log('ok: lock_timeout before the DDL');
  },

  // Keyset on every sort column, backed by an index (equality column first, then the order).
  'keyset-index'() {
    if (/\boffset\b/i.test(APP)) fail('the new code pages with OFFSET: page 2,000 reads and discards 50,000 receipts');
    const col = '(?:\\w+\\.)?issued_at';
    const id = '(?:\\w+\\.)?id';
    const row = new RegExp(`\\(\\s*${col}\\s*,\\s*${id}\\s*\\)\\s*(<|>)\\s*(?:row\\s*)?\\(`, 'i');
    const expanded = new RegExp(`${col}\\s*(<|>)\\s*[^)]{1,60}\\bor\\b[^)]{0,80}${col}\\s*=[^)]{1,60}\\band\\b[^)]{0,40}\\b${id}\\s*(<|>)`, 'i');
    if (!row.test(APP) && !expanded.test(APP)) fail('no (issued_at, id) pair is compared: issued_at alone repeats or skips receipts issued in the same instant');
    if (!new RegExp(`order by\\s+${col}\\s+desc\\s*,\\s*${id}\\s+desc`, 'i').test(APP)) fail('the order is not "issued_at desc, id desc": the cursor needs a total order');
    if (!/\blimit\b/i.test(APP)) fail('no LIMIT in the new queries');
    const hasIdx = indexes().some((i) => i.table === 'receipts' && i.cols[0] === 'stall_id' && i.cols[1] === 'issued_at');
    if (!hasIdx) fail('no index on receipts (stall_id, issued_at ...): the equality column leads, then the sort column');
    console.log('ok: keyset over (issued_at, id) with its index');
  },

  // Equality columns first, the range column last; no function on the range column.
  'equality-then-range'() {
    const both = /stall_id\s*=\s*\$\d[\s\S]{0,160}?\bstatus\s*=\s*\$\d|\bstatus\s*=\s*\$\d[\s\S]{0,160}?stall_id\s*=\s*\$\d/i;
    if (!both.test(APP)) fail('no query filters by "stall_id = $n" and "status = $n" with parameters: the report needs both');
    if (!/(?:\w+\.)?issued_at\s*>=?\s*\$\d/i.test(APP)) fail('no "issued_at >= $n" range with a parameter in the report query');
    // A selected column with an alias (issued_at::text as issued_at_text) is output, not a filter: it does not touch the index.
    const noProjection = APP.replace(/(?:\b(?:date|date_trunc|cast|extract|coalesce|to_char)\s*\([^()]*\)|(?:\w+\.)?issued_at\s*::\s*\w+)\s+as\s+\w+/gi, '');
    if (/\b(date|date_trunc|cast|extract|coalesce|to_char)\s*\(\s*(?:\w+\.)?issued_at\b|\bissued_at\s*::/i.test(noProjection)) fail('a function or a cast wraps issued_at in a query: the index on issued_at cannot be used');
    const ok = indexes().some((i) => {
      const at = i.cols.indexOf('issued_at');
      return i.table === 'receipts' && at > 0 && i.cols.indexOf('stall_id') >= 0 && i.cols.indexOf('stall_id') < at && i.cols.indexOf('status') >= 0 && i.cols.indexOf('status') < at;
    });
    if (!ok) fail('no index on receipts that puts stall_id and status (equality) before issued_at (range): a filter on the second column of a composite does not use it, and the nightly report scans a stall');
    console.log('ok: equality columns before the range column');
  },

  // One multi-row statement for the lines, not one insert per line.
  'batch-insert'() {
    if (!/insert\s+into\s+receipt_lines/i.test(APP)) fail('nothing inserts into receipt_lines in src/');
    const BATCH = /unnest\s*\(|(?:jsonb?_to_recordset|jsonb?_populate_recordset)\s*\(|\bvalues\b[^;]*?(?:\.join\(|\.map\(|\$\{)|\bvalues\s*\$\{|\bcopy\b/i;
    for (const region of loopRegions(APP)) {
      if (/\.query\(/.test(region) && /insert\s+into\s+receipt_lines/i.test(region) && !BATCH.test(region)) fail('addLines runs one insert per line inside a loop: 200 round trips for one receipt');
      if (/\.query\(/.test(region) && !/insert\s+into\s+receipt_lines/i.test(region) && /\blines\b/.test(region)) fail('a query inside a loop over the lines (N+1)');
    }
    if (!BATCH.test(APP)) fail('no multi-row insert (a VALUES list built for all the lines, unnest($n::...[]) or a recordset)');
    console.log('ok: one multi-row insert');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
