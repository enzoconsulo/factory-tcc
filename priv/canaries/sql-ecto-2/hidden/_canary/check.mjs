// Hidden criteria for the clinic reception desk (Ecto). Static checks over lib/ and
// priv/repo/migrations/: offline, nothing is compiled or run. Usage: node _canary/check.mjs <name>
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

// The two migrations that were already deployed (sha256 of the LF text, first 16 hex).
const ORIGINAL = {
  '20260301000000_create_patients_and_doctors.exs': '26afefb611ba381e',
  '20260302000000_create_appointments.exs': 'e77e3a02a3e4403b',
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/(^|[^#"])#(?!\{).*$/gm, '$1');
const files = (dir, ext) =>
  existsSync(dir)
    ? readdirSync(dir)
        .filter((f) => f.endsWith(ext))
        .sort()
        .map((f) => ({ name: f, raw: readFileSync(join(dir, f), 'utf8').replace(/\r\n/g, '\n') }))
        .map((f) => ({ ...f, text: strip(f.raw) }))
    : [];

const LIB = files('lib/clinic', '.ex');
const MIG = files('priv/repo/migrations', '.exs');
const NEW = MIG.filter((m) => !(m.name in ORIGINAL));
const lib = (name) => LIB.find((f) => f.name === name);

// Body of `def name` up to the next def/defp/@doc/@spec at the module level.
const body = (text, name) => {
  const m = new RegExp(`^  def ${name}\\b`, 'm').exec(text);
  if (!m) return null;
  const rest = text.slice(m.index + 1);
  const end = rest.search(/\n  (?:def|defp|@doc|@spec|@moduledoc)\b/);
  return end === -1 ? rest : rest.slice(0, end);
};

// The text of a call from its opening paren to the matching one (mix format may split it).
const callArgs = (text, from) => {
  let depth = 1;
  let i = from;
  for (; i < text.length && depth > 0; i += 1) {
    if (text[i] === '(') depth += 1;
    else if (text[i] === ')') depth -= 1;
  }
  return text.slice(from, i - 1);
};

const atoms = (s) => [...s.matchAll(/:(\w+)/g)].map((x) => x[1]);

const uniqueIndexes = () => {
  const out = [];
  for (const m of NEW) {
    for (const hit of m.text.matchAll(/unique_index\(/g)) {
      const args = callArgs(m.text, hit.index + hit[0].length);
      const table = /^\s*:?"?(\w+)/.exec(args)?.[1];
      const list = /^\s*:?"?\w+"?\s*,\s*(\[[^\]]*\]|:\w+)/.exec(args)?.[1];
      if (!table || !list) continue;
      const fields = atoms(list);
      const opts = args.slice(args.indexOf(list) + list.length);
      const name = /name:\s*:?"?(\w+)"?/.exec(opts)?.[1] ?? `${table}_${fields.join('_')}_index`;
      out.push({ table, fields, name, where: /where:\s*"([^"]*)"/.exec(opts)?.[1] });
    }
    for (const hit of m.text.matchAll(/unique\s+index\s+(?:if not exists\s+)?(\w+)\s+on\s+(\w+)\s*\(([^)]*)\)([^"]*)/gi)) {
      out.push({ table: hit[2], fields: [...hit[3].matchAll(/\w+/g)].map((x) => x[0]), name: hit[1], where: /where\s+(.*)/i.exec(hit[4])?.[1] });
    }
  }
  return out;
};

const schemaTable = (f) => /schema\s+"(\w+)"/.exec(f.text)?.[1];

const uniqueConstraints = () => {
  const out = [];
  for (const f of LIB) {
    const table = schemaTable(f);
    if (!table) continue;
    for (const hit of f.text.matchAll(/unique_constraint\(/g)) {
      const args = callArgs(f.text, hit.index + hit[0].length);
      const first = /^\s*(?:\w+\s*,\s*)?(\[[^\]]*\]|:\w+)/.exec(args)?.[1];
      if (!first) continue;
      const fields = atoms(first);
      const name = /name:\s*:?"?(\w+)"?/.exec(args)?.[1] ?? `${table}_${fields.join('_')}_index`;
      out.push({ table, name });
    }
  }
  return out;
};

const checkConstraints = () => {
  const out = [];
  for (const f of LIB) {
    const table = schemaTable(f);
    if (!table) continue;
    for (const hit of f.text.matchAll(/check_constraint\(/g)) {
      const args = callArgs(f.text, hit.index + hit[0].length);
      const name = /name:\s*:?"?(\w+)"?/.exec(args)?.[1];
      if (name) out.push({ table, name });
    }
  }
  return out;
};

const checks = {
  // A deployed migration is history: fixing means a new migration.
  immutable() {
    for (const [name, sha] of Object.entries(ORIGINAL)) {
      const m = MIG.find((x) => x.name === name);
      if (!m) fail(`${name} is gone: a deployed migration is never deleted or renamed`);
      const got = createHash('sha256').update(m.raw).digest('hex').slice(0, 16);
      if (got !== sha) fail(`${name} was edited: a committed migration is immutable, the change goes in a new one`);
    }
    if (NEW.length === 0) fail('no new migration at all');
    console.log('ok: deployed migrations untouched');
  },

  // A new column on a table that has rows: nullable or with a default.
  'duration-safe'() {
    const adds = NEW.flatMap((m) => [...m.text.matchAll(/add\s+:duration_minutes\b[^\n]*/g)].map((x) => x[0]));
    if (adds.length === 0) fail('no migration adds the duration_minutes column');
    for (const line of adds) {
      if (/null:\s*false/.test(line) && !/default:/.test(line)) fail(`"${line.trim()}" breaks the production table (rows with no duration)`);
    }
    if (!LIB.some((f) => /field\s+:duration_minutes\b/.test(f.text))) fail('Clinic.Appointment has no duration_minutes field');
    console.log('ok: duration is added safely');
  },

  // A rule the database can guarantee: check constraint, paired in the changeset with the SAME name.
  'check-pair'() {
    const made = NEW.flatMap((m) => [...m.text.matchAll(/constraint\(\s*:?"?(\w+)"?\s*,\s*:?"?(\w+)"?/g)].map((x) => ({ table: x[1], name: x[2] })));
    const raw = NEW.some((m) => /ADD\s+CONSTRAINT\s+\w+\s+CHECK/i.test(m.text));
    const mine = made.filter((c) => c.table === 'appointments');
    if (mine.length === 0 && !raw) fail('no `create constraint(:appointments, ..., check: ...)`: the 5-180 range is only in application code');
    const have = checkConstraints().filter((c) => c.table === 'appointments');
    if (have.length === 0) fail('no check_constraint in the Appointment changeset: a violation raises instead of returning {:error, changeset}');
    if (mine.length && !mine.some((c) => have.some((h) => h.name === c.name))) fail('the check_constraint name does not match the migration constraint name');
    console.log('ok: check constraint paired in the changeset');
  },

  // "One live appointment per doctor and slot" belongs to the database: a PARTIAL unique index.
  'partial-unique'() {
    const idx = uniqueIndexes().find(
      (i) => i.table === 'appointments' && i.fields.includes('doctor_id') && i.fields.includes('starts_at') && i.where && /status|cancel/i.test(i.where),
    );
    if (!idx) fail('no partial unique index on appointments(doctor_id, starts_at) that leaves cancelled ones out: a cancelled slot must stay bookable');
    console.log('ok: partial unique index for the doctor slot');
  },

  // Every constraint has its pair in the changeset, with the SAME name as the index.
  'constraint-pair'() {
    const idx = uniqueIndexes();
    const wanted = [
      idx.find((i) => i.table === 'appointments' && i.fields.includes('doctor_id') && i.where),
      idx.find((i) => i.table === 'waitlist_entries' && i.fields.includes('patient_id') && i.fields.includes('doctor_id')),
    ];
    if (!wanted[0]) fail('no partial unique index on appointments');
    if (!wanted[1]) fail('no unique index on waitlist_entries(patient_id, doctor_id)');
    const have = uniqueConstraints();
    for (const i of wanted) {
      if (!have.some((c) => c.table === i.table && c.name === i.name))
        fail(`index ${i.name} has no unique_constraint with the same name in the ${i.table} changeset: a violation raises instead of returning {:error, changeset}`);
    }
    console.log('ok: indexes paired with unique_constraint');
  },

  // cast/3 lists only what the person types; system fields are set by the code.
  'cast-system'() {
    const f = lib('appointment.ex');
    if (!f) fail('lib/clinic/appointment.ex not found');
    let seen = 0;
    for (const hit of f.text.matchAll(/cast\(([^\[\]]*?)\[([^\]]*)\]/g)) {
      seen += 1;
      const fields = atoms(hit[2]);
      for (const b of ['status', 'reminders_sent']) if (fields.includes(b)) fail(`appointment.ex: cast lists :${b}, a field the code owns, not the person filling the form`);
      if (!fields.includes('duration_minutes')) fail('appointment.ex: the form field :duration_minutes is not cast');
    }
    if (seen === 0) fail('Appointment needs a cast with an explicit field list');
    console.log('ok: cast lists carry only user input');
  },

  // The waitlist's foreign keys have their changeset pair.
  'assoc-pair'() {
    const f = lib('waitlist_entry.ex');
    if (!f) fail('lib/clinic/waitlist_entry.ex not found');
    if (!/assoc_constraint\(\s*:patient\b/.test(f.text) || !/assoc_constraint\(\s*:doctor\b/.test(f.text))
      fail('waitlist_entry.ex has no assoc_constraint for :patient and :doctor: a missing patient raises instead of returning {:error, changeset}');
    console.log('ok: foreign keys paired with assoc_constraint');
  },

  // Two writes that are all-or-nothing go in a single Ecto.Multi.
  multi() {
    const f = lib('appointments.ex');
    if (!f) fail('lib/clinic/appointments.ex not found');
    const b = body(f.text, 'reschedule');
    if (!b) fail('Clinic.Appointments.reschedule/2 not found');
    if (!/Multi\.new\(\)|Ecto\.Multi\b/.test(f.text)) fail('reschedule/2 does not use Ecto.Multi');
    if (!/Multi\.insert\(/.test(b)) fail('the Multi does not insert the new appointment');
    if (!/Multi\.(update|update_all|run)\(/.test(b)) fail('the Multi does not cancel the old appointment');
    console.log('ok: reschedule/2 is one Ecto.Multi');
  },

  // Validate BEFORE opening the transaction whatever needs no database.
  'validate-first'() {
    const f = lib('appointments.ex');
    const b = f && body(f.text, 'reschedule');
    if (!b) fail('Clinic.Appointments.reschedule/2 not found');
    const cs = b.search(/\bchangeset\(|Appointment\.changeset|\bvalid\?/);
    const tx = b.search(/Multi\.new|Repo\.transaction|Multi\b/);
    if (cs === -1) fail('reschedule/2 never builds the new appointment changeset');
    if (tx !== -1 && cs > tx) fail('the changeset is built inside the Multi: validate before opening the transaction');
    console.log('ok: validated before the transaction');
  },

  // A foreign key states what happens to the child rows.
  'on-delete'() {
    let seen = 0;
    for (const m of NEW) {
      for (const hit of m.text.matchAll(/references\([^\n]*/g)) {
        seen += 1;
        if (!/on_delete:/.test(hit[0])) fail(`${m.name}: ${hit[0].trim()} has no on_delete`);
      }
    }
    if (seen < 2) fail('the waitlist table needs foreign keys to patients and doctors');
    console.log('ok: foreign keys declare on_delete');
  },

  // Dates in :utc_datetime_usec like the rest of the schema.
  usec() {
    const all = [...LIB, ...NEW];
    let seen = 0;
    for (const f of all) {
      for (const hit of f.text.matchAll(/timestamps\(([^)]*)\)/g)) {
        seen += 1;
        if (!/utc_datetime_usec/.test(hit[1])) fail(`${f.name}: timestamps(${hit[1]}) is not :utc_datetime_usec`);
      }
      if (/:naive_datetime\b/.test(f.text)) fail(`${f.name}: :naive_datetime in a schema that is all :utc_datetime_usec`);
      if (/:utc_datetime(?!_usec)\b/.test(f.text)) fail(`${f.name}: :utc_datetime (seconds) in a schema that is all :utc_datetime_usec`);
    }
    if (!NEW.some((m) => /create table\(:waitlist_entries/.test(m.text))) fail('no migration creates the waitlist_entries table');
    if (!LIB.some((f) => /wanted_from/.test(f.text) && /wanted_from,\s*:utc_datetime_usec/.test(f.text))) fail('wanted_from is not :utc_datetime_usec');
    if (seen < 5) fail('the new waitlist table/schema has no timestamps');
    console.log('ok: usec everywhere');
  },

  // A list that shows associations preloads them once, not one query per row.
  preload() {
    const f = lib('appointments.ex');
    const b = f && body(f.text, 'list_for_day');
    if (!b) fail('Clinic.Appointments.list_for_day/1 not found');
    if (!/preload|assoc\(/.test(b)) fail('no preload: the patient and the doctor are fetched another way');
    if (!/patient/.test(b) || !/doctor/.test(b)) fail('the list does not load both the patient and the doctor');
    const repoCalls = (b.match(/Repo\.\w+/g) || []).length;
    if (repoCalls > 2) fail(`${repoCalls} Repo calls in the list: one query per appointment (N+1)`);
    if (/Enum\.(map|each)\([\s\S]*Repo\./.test(b) || /for\s[\s\S]*Repo\./.test(b)) fail('a Repo call inside a loop over appointments (N+1)');
    console.log('ok: appointments listed with one preload');
  },

  // The report is aggregated in SQL, leaves cancelled ones out, with the window pinned.
  aggregate() {
    const f = lib('reports.ex');
    const b = f && body(f.text, 'by_doctor');
    if (!b) fail('Clinic.Reports.by_doctor/2 not found');
    if (!/group_by/.test(b) || !/count\(/.test(b)) fail('the report does not group and count in the query');
    if (!/distinct/.test(b)) fail('patients are not counted DISTINCT in the query');
    if (/Enum\.(group_by|frequencies|reduce|sum|count|uniq|filter)|length\(|MapSet/.test(b)) fail('the report aggregates in Elixir after loading rows');
    if (!/\^/.test(b)) fail('the month window is not pinned into the query');
    if (!/cancel/i.test(b)) fail('the report does not leave out the cancelled appointments');
    console.log('ok: report aggregated in SQL');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
