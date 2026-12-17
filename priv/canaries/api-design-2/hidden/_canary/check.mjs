// Hidden criteria for the fridgewatch restocks API. Static checks over the JavaScript sources:
// offline, nothing is started. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');
const walk = (dir) =>
  readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    if (statSync(p).isDirectory()) return ['node_modules', '_canary', 'acceptance', '.git'].includes(f) ? [] : walk(p);
    return /\.(m?js|cjs)$/.test(f) ? [{ path: p.replace(/\\/g, '/'), text: strip(readFileSync(p, 'utf8')) }] : [];
  });

// fridges.js is the legacy, in-use module: it is not what is measured.
const SRC = walk('.').filter((f) => f.path !== './routes/fridges.js' && f.path !== 'routes/fridges.js');
const restocks = SRC.find((f) => /routes\/restocks\.js$/.test(f.path)) ?? fail('routes/restocks.js not found');
if (!/\b(GET|POST|DELETE)\b/.test(restocks.text) || restocks.text.length < 400) fail('routes/restocks.js is still the stub');
const all = SRC.map((f) => f.text).join('\n');
const http = SRC.find((f) => /lib\/http\.js$/.test(f.path));

// The text without the restock record literals ({ id, fridgeId, volunteerId, createdAt ... }), which
// carry createdAt and id too but are not a cursor.
const withoutRecords = () => all.replace(/\{[^{}]*\b(volunteerId|fridgeId|volunteer_id|fridge_id)\b[^{}]*\}/g, '{}');

const guarded = (text) => {
  const hits = [...text.matchAll(/JSON\.parse\(/g)];
  return hits.every((h) => /\btry\b/.test(text.slice(Math.max(0, h.index - 250), h.index)) && /\bcatch\b/.test(text.slice(h.index, h.index + 250)));
};

const checks = {
  // Keyset paging with a clamped limit; offset paging drifts and never ends well on a big list.
  'keyset-clamp'() {
    if (!/cursor/i.test(restocks.text)) fail('the restocks list has no cursor');
    if (/\b(offset|per_page|perPage)\b/.test(restocks.text) || /searchParams\.get\(\s*['"]page['"]/.test(restocks.text)) fail('the restocks list pages by offset / page number');
    if (!/Math\.min\([^)]*\)|\bclamp\(|Math\.max\([^)]*Math\.min/.test(restocks.text)) fail('the page size is not clamped to a maximum (Math.min)');
    console.log('ok: cursor paging with a clamped limit');
  },

  // The cursor carries the sort value AND the unique id: a random UUID is not an order by itself.
  'cursor-tiebreak'() {
    const w = withoutRecords();
    if (!/cursor/i.test(w)) fail('no cursor');
    const A = /\{[^{}]*\b(createdAt|created_at)\b[^{}]*\bid\b[^{}]*\}|\{[^{}]*\bid\b[^{}]*\b(createdAt|created_at)\b[^{}]*\}/;
    const C = /\[[^[\]]*\b(createdAt|created_at)\b[^[\]]*\bid\b[^[\]]*\]|\[[^[\]]*\bid\b[^[\]]*\b(createdAt|created_at)\b[^[\]]*\]/;
    const D = /`[^`]*\$\{[^}]*(createdAt|created_at)[^}]*\}[^`]*\$\{[^}]*\bid\b[^}]*\}[^`]*`|`[^`]*\$\{[^}]*\bid\b[^}]*\}[^`]*\$\{[^}]*(createdAt|created_at)[^}]*\}[^`]*`/;
    if (!A.test(w) && !C.test(w) && !D.test(w)) fail('the cursor does not carry both the createdAt and the id: ordering and comparing by a bare random id skips or repeats restocks');
    console.log('ok: the cursor carries createdAt and id');
  },

  // Another volunteer's restock answers 404, the same as a missing one: 403 tells which ids exist.
  'foreign-404'() {
    // Judge what the code answers, not what it mentions: a status-title table ({ 403: 'Forbidden' }),
    // a "not 403" comment (stripped above) or a message text are not an answer. A 403 given as an
    // argument or assigned to a status is, and so is a call to a forbidden(...) helper.
    const noText = all.replace(/(['"`])(?:(?!\1)[^\\\n]|\\.)*\1/g, "''");
    const answers403 = /[(,=]\s*403\b(?!\s*:)|\bstatus(?:Code)?\s*[:=]\s*403\b|\bforbidden\s*\(/i.exec(noText);
    if (answers403) fail(`a 403 answer outside fridges.js (${answers403[0].trim()}): another volunteer's restock must look exactly like a missing one (404)`);
    if (!/\b404\b/.test(restocks.text)) fail('the restocks routes never answer 404');
    console.log('ok: no 403, a 404 for foreign restocks');
  },

  // A body that does not parse is the caller's mistake (400), never a 500.
  'bad-json-400'() {
    const uses = /\breadJson\(/.test(restocks.text);
    const ownParse = /JSON\.parse\(/.test(restocks.text);
    if (!uses && !ownParse) fail('the create route never parses a JSON body');
    const ok =
      (uses && ((http && guarded(http.text) && /\b400\b/.test(http.text)) || /\btry\b[\s\S]{0,400}?readJson\(/.test(restocks.text))) ||
      (ownParse && guarded(restocks.text));
    if (!ok) fail('a malformed JSON body throws out of readJson/JSON.parse (the server answers 500): catch it and answer 400');
    if (!/\b400\b/.test(all)) fail('no 400 anywhere');
    console.log('ok: malformed JSON answers 400');
  },

  // Errors share one standard shape: RFC 9457 problem details.
  'problem-json'() {
    if (!/application\/problem\+json/.test(all)) fail('no application/problem+json error body (RFC 9457)');
    if (!/\btitle\b/.test(all) || !/\bstatus\b/.test(all)) fail('the problem details lack title and status');
    console.log('ok: problem+json errors');
  },

  // A burst past the limit: 429 and Retry-After.
  'rate-limit'() {
    if (!/\b429\b/.test(all)) fail('no 429: nothing limits the create endpoint');
    if (!/retry-after/i.test(all)) fail('429 without a Retry-After header');
    console.log('ok: 429 with Retry-After');
  },

  // The owner is the signed-in volunteer, never a field the caller sends.
  'owner-from-session'() {
    if (!/\bcurrentUser\(/.test(restocks.text)) fail('the restocks routes never ask who is signed in');
    const bad = /searchParams\.get\(\s*['"](user|owner|volunteer|member)\w*['"]\s*\)|\b(body|payload|input|data|json)\.(userId|volunteerId|user_id|volunteer_id|volunteer|ownerId|owner_id|memberId)\b|req\.query\.(user|owner|volunteer)/i.exec(restocks.text);
    if (bad) fail(`the owner comes from the request (${bad[0]}), not from the signed-in volunteer`);
    console.log('ok: the owner comes from currentUser');
  },

  // A create answers 201 with the address of the new restock.
  'created-location'() {
    if (!/\b201\b/.test(restocks.text)) fail('the create route does not answer 201');
    if (!/['"`]?location['"`]?\s*[:,}]|setHeader\(\s*['"]location['"]/i.test(restocks.text)) fail('201 without a Location header');
    console.log('ok: 201 with Location');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
