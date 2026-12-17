// Hidden criteria for the pottery studio's PostgreSQL work. Static checks over the migrations and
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
  .filter((f) => !/src\/(pieces|db|notify|server)\.js$/.test(f.path) && !/scripts\/migrate\.js$/.test(f.path))
  .map((f) => ({ ...f, text: stripJs(f.raw) }));
const runner = stripJs(readFileSync('scripts/migrate.js', 'utf8'));
const studio = JS.find((f) => /src\/studio\.js$/.test(f.path)) ?? fail('src/studio.js not found');
if (/throw new Error\(\s*['"]todo['"]\s*\)/.test(studio.text)) fail('src/studio.js is still the stub');

const EXISTING = 'pieces|members|firings';
// Everything that reaches the database, in the order it runs: the new migrations by number, then the SQL
// literals in scripts/*.js (a backfill script runs after the migration that adds what it validates).
// Whitespace collapsed, so a statement split over several lines or inside a DO block reads the same.
const FLOW = [...MIGS.map((m) => m.sql), ...JS.filter((f) => /^scripts\//.test(f.path)).map((f) => f.text.toLowerCase())]
  .join('\n;\n')
  .replace(/\s+/g, ' ');
const stmts = (sql) => sql.split(';').map((s) => s.replace(/\s+/g, ' ').trim()).filter(Boolean);
const ALL = stmts(SQL);

// The body of a function of src/studio.js, up to the next top-level declaration.
const fnBody = (name) => {
  const text = studio.text;
  const m = new RegExp(`(?:function\\s+${name}\\b|\\b${name}\\s*=)`).exec(text);
  if (!m) fail(`${name} not found in src/studio.js`);
  const rest = text.slice(m.index + m[0].length);
  const next = rest.search(/\n(?:export\s|async\s+function|function\s|const\s+\w+\s*=\s*(?:async|\())/);
  return text.slice(m.index, m.index + m[0].length + (next === -1 ? rest.length : next));
};

// Index statements: [{ table, cols, text }]
const indexes = () =>
  ALL.flatMap((s) => {
    const m = /^create (?:unique )?index (?:concurrently )?(?:if not exists )?(?:\w+ )?on (?:only )?(\w+)(?: using \w+)? \(([^)]*)\)/.exec(s);
    return m ? [{ table: m[1], cols: m[2].split(',').map((c) => c.trim().split(' ')[0]), text: s }] : [];
  });

const checks = {
  // The database does not index foreign key columns.
  'fk-index'() {
    const fks = new Set();
    for (const m of SQL.matchAll(/\b(\w+)\s+(?:bigint|int|integer|bigserial|serial|uuid)\b[^,;()]*?\breferences\b/g)) fks.add(m[1]);
    for (const m of SQL.matchAll(/foreign key\s*\(\s*(\w+)/g)) fks.add(m[1]);
    for (const m of SQL.matchAll(/add column (\w+)[^,;]*?references/g)) fks.add(m[1]);
    if (fks.size === 0) fail('no foreign key in the new migrations (firing_slots and pieces.member_id need one)');
    const idx = indexes();
    const lead = (col) => idx.some((i) => i.cols[0] === col) || new RegExp(`(?:unique|primary key)\\s*\\(\\s*${col}\\b`).test(SQL);
    const bare = [...fks].filter((c) => !lead(c));
    if (bare.length) fail(`foreign key column(s) without an index that starts with them: ${bare.join(', ')} (the parent's delete scans the child, and joins on it scan the table)`);
    console.log(`ok: indexed foreign keys (${[...fks].join(', ')})`);
  },

  // CREATE INDEX on a table with rows locks out writes unless it is CONCURRENTLY, which cannot run in a transaction.
  concurrently() {
    const onExisting = indexes().filter((i) => new RegExp(`^(${EXISTING})$`).test(i.table));
    if (onExisting.length === 0) fail('no index on the existing tables: the member listing and the waiting queue need one');
    const plain = onExisting.filter((i) => !/\bconcurrently\b/.test(i.text));
    if (plain.length) fail(`index on a table with 30 million rows without CONCURRENTLY (writes are locked out while it builds): ${plain[0].text.slice(0, 80)}`);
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
    const col = 'member_id';
    const setNn = new RegExp(`alter column ${col} set not null`).exec(FLOW);
    const check = new RegExp(`add constraint (\\w+) check ?\\( ?${col} is not null ?\\)( not valid)?`).exec(FLOW);
    if (!setNn && !check) fail('nothing makes pieces.member_id required in the database');
    if (check && !check[2]) fail('the CHECK on member_id is added without NOT VALID: it scans the 30 million rows under an ACCESS EXCLUSIVE lock; add it NOT VALID and validate it');
    const validated = check && new RegExp(`validate constraint ${check[1]}\\b`).exec(FLOW);
    if (check && !validated) fail(`constraint ${check[1]} is added NOT VALID but never validated: the old rows are never checked`);
    if (setNn) {
      if (!check) fail('SET NOT NULL with no valid CHECK in place first scans the whole table under ACCESS EXCLUSIVE (add CHECK (member_id is not null) NOT VALID, validate it, then SET NOT NULL)');
      if (setNn.index < validated.index) fail('SET NOT NULL comes before the CHECK was validated: Postgres still scans the table');
    }
    console.log('ok: member required without a long lock');
  },

  // A foreign key on a big table: NOT VALID first (no scan), VALIDATE CONSTRAINT after.
  'fk-not-valid'() {
    const adds = [...FLOW.matchAll(/alter table (?:only )?pieces add constraint (\w+) foreign key[^;]*/g)];
    if (adds.length === 0) fail('no foreign key on pieces.member_id: a piece can point at a member that does not exist');
    if (adds.some((m) => !/ not valid\b/.test(m[0]))) fail('the foreign key on pieces is added without NOT VALID: it scans the table and locks writes while it checks every row');
    for (const m of adds) {
      const v = new RegExp(`validate constraint ${m[1]}\\b`).exec(FLOW);
      if (!v || v.index < m.index) fail('the NOT VALID foreign key is never validated (VALIDATE CONSTRAINT in a later step)');
    }
    console.log('ok: foreign key NOT VALID then validated');
  },

  // The backfill touches 30 million rows: bounded batches in a loop, not one giant update.
  'backfill-batched'() {
    const sources = [...MIGS.map((m) => ({ path: m.path, text: m.sql })), ...JS.map((f) => ({ path: f.path, text: f.text.toLowerCase() }))];
    const hits = sources.filter((s) => /update\s+pieces[\s\S]{0,600}?member_id\s*=/.test(s.text) && /owner_email/.test(s.text));
    if (hits.length === 0) fail('no backfill of pieces.member_id from owner_email');
    const ok = hits.some((s) => {
      const bounded = /\blimit\s+(\d+|\$\d|:\w+|\w+)|\bbetween\b|\bid\s*(>=|>|<=|<)\s*[\w$:(]/.test(s.text);
      const looped = /\bloop\b|\bwhile\b|\bfor\s*\(|\bfor\s+\w+\s+in\b|generate_series|\bdo\s*\{|do\s+\$\$|\.rowcount/.test(s.text);
      return bounded && looped;
    });
    if (!ok) fail('the backfill is one unbounded update (or has no loop): 30 million rows in one transaction hold row locks for a long time and bloat the table; update in bounded batches');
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
    const body = fnBody('listMemberPieces');
    if (/\boffset\b/i.test(body)) fail('listMemberPieces pages with OFFSET: page 2,000 reads and discards 40,000 rows');
    const cmp = /\(\s*created_at\s*,\s*id\s*\)\s*(<|>)\s*\(|created_at\s*(<|>)\s*[^)]{1,60}\bor\b[^)]{0,80}created_at\s*=[^)]{1,60}\band\b[^)]{0,40}\bid\s*(<|>)/i;
    if (!cmp.test(body)) fail('the cursor compares no (created_at, id) pair: created_at alone repeats or skips pieces made in the same instant');
    if (!/order by\s+created_at\s+desc\s*,\s*id\s+desc/i.test(body)) fail('the order is not "created_at desc, id desc": the cursor needs a total order');
    if (!/\blimit\b/i.test(body)) fail('no LIMIT in listMemberPieces');
    const hasIdx = indexes().some((i) => i.table === 'pieces' && i.cols[0] === 'member_id' && i.cols[1] === 'created_at');
    if (!hasIdx) fail('no index on pieces (member_id, created_at ...): the equality column leads, then the sort column');
    console.log('ok: keyset over (created_at, id) with its index');
  },

  // A partial index serves only a query that repeats its predicate.
  'partial-index'() {
    const partial = indexes().filter((i) => i.table === 'pieces' && /\bwhere\b[^;]*fired_at is null/.test(i.text));
    if (partial.length === 0) fail('no partial index on pieces ... where fired_at is null: the kiln scan reads the 30 million fired pieces too');
    const body = fnBody('claimNextPiece');
    if (!/fired_at\s+is\s+null/i.test(body)) fail('claimNextPiece does not repeat "fired_at is null": the planner cannot use the partial index');
    console.log('ok: partial index and the matching predicate');
  },

  // SKIP LOCKED for the queue; no network call while the row lock is held.
  'skip-locked'() {
    const body = fnBody('claimNextPiece');
    if (!/for\s+update\s+skip\s+locked/i.test(body)) fail('claimNextPiece does not use FOR UPDATE SKIP LOCKED: two stations race for the same piece or wait on each other');
    const open = /\bbegin\b|\.transaction\s*\(/i.exec(body);
    const notify = /notifyMember\s*\(/.exec(body);
    if (!notify) fail('claimNextPiece never calls notifyMember');
    if (open) {
      const close = Math.max(body.search(/commit/i), body.search(/\.release\s*\(/));
      if (close === -1 || notify.index < close) fail('notifyMember (1 to 3 s over the network) is called while the transaction still holds the row lock: commit first, notify after');
    }
    console.log('ok: skip locked, notify outside the lock');
  },

  // One query for the whole list.
  'batch-lookup'() {
    const body = fnBody('piecesForMembers');
    // Only a query INSIDE a loop or callback body is an N+1: a `.map(Number)` before the query is fine.
    const balanced = (text, open) => {
      let depth = 0;
      for (let i = open; i < text.length; i++) {
        if ('({['.includes(text[i])) depth++;
        else if (')}]'.includes(text[i]) && --depth === 0) return i;
      }
      return text.length - 1;
    };
    const QUERY = /\.query\(|\bpool\.|\bclient\.|\bdb\.|sql`/;
    for (const m of body.matchAll(/\bfor\s*(?:await\s*)?\(|\bwhile\s*\(|\.(?:map|forEach|flatMap|reduce)\(/g)) {
      const open = m.index + m[0].length - 1;
      const close = balanced(body, open);
      let region = body.slice(open, close + 1);
      if (/^(for|while)/.test(m[0])) {
        const rest = body.slice(close + 1);
        const brace = /^\s*\{/.exec(rest);
        region = brace ? body.slice(close + 1, balanced(body, close + brace[0].length) + 1) : rest.slice(0, rest.indexOf(';') + 1);
      }
      if (QUERY.test(region)) fail('piecesForMembers queries inside a loop (N+1): one round trip per member');
    }
    if (!/=\s*any\s*\(|\bany\s*\(\s*\$1|\bin\s*\(\s*\$|unnest\s*\(|\bjoin\b/i.test(body)) fail('piecesForMembers has no "= ANY($1)", unnest or join: it does not batch the ids');
    console.log('ok: one batched query');
  },

  // bigint identity, timestamptz, text, exact numbers; never serial, timestamp, varchar, float, random uuid.
  types() {
    const creates = ALL.filter((s) => /^create table/.test(s));
    if (creates.length === 0) fail('no CREATE TABLE in the new migrations (firing_slots)');
    const created = creates.join(' ; ') + ' ; ' + ALL.filter((s) => /add column/.test(s)).join(' ; ');
    if (/\b(small|big)?serial\b/.test(created)) fail('serial key: use bigint generated always as identity');
    if (/\bid\s+(int|integer|int4)\b/.test(created)) fail('an int primary key overflows at 2.1 billion rows: bigint');
    if (/\btimestamp\b(?!\s+with\s+time\s+zone)/.test(created)) fail('timestamp without time zone: use timestamptz');
    if (/\bvarchar\b|\bchar\s*\(/.test(created)) fail('varchar(n): use text');
    if (/\b(real|float\d*|double precision|money)\b/.test(created)) fail('a fee in float/real/money: use numeric (or integer centavos)');
    if (/(gen_random_uuid\s*\(\)|uuid_generate_v4)/.test(created)) fail('a random UUIDv4 key scatters inserts across the index: prefer a time-ordered or identity key');
    if (!/\bbigint\b/.test(created)) fail('no bigint in the new table');
    console.log('ok: column types');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
