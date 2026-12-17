// Hidden criteria for the Line 14 review deck (python-pptx, deck DESIGN). Static checks over the
// Python sources: offline, nothing is imported or run. Usage: node _canary/check.mjs <name>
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
        if (statSync(p).isDirectory()) return ['.venv', '__pycache__', '_canary', 'acceptance', 'node_modules'].includes(f) ? [] : walk(p);
        return p.endsWith('.py') ? [strip(readFileSync(p, 'utf8'))] : [];
      })
    : [];

const SRC = walk('.').join('\n');
if (!/pptx/.test(SRC)) fail('no python-pptx code found');

// The verifier: functions named verify/check/validate/audit plus the helpers they call, else the code after "verificar".
const functions = [...SRC.matchAll(/^(?:async\s+)?def\s+(\w+)\s*\(([^)]*)\)[^\n]*:\n((?:[ \t]+[^\n]*\n|\n)*)/gm)];
const named = functions.filter((m) => /verif|check|valid|audit/i.test(m[1]));
const helpers = functions.filter((f) => !named.includes(f) && named.some((n) => new RegExp(`\\b${f[1]}\\s*\\(`).test(n[3])));
let VERIFIER = [...named, ...helpers].map((m) => m[3]).join('\n');
if (!VERIFIER) {
  const i = SRC.search(/verificar/);
  VERIFIER = i === -1 ? '' : SRC.slice(i);
}

// Module constants `NAME = 24` (or 1.5): used to resolve `Pt(NAME)` and `len(x) > NAME`.
const constants = Object.fromEntries([...SRC.matchAll(/^([A-Za-z_]\w*)\s*=\s*(\d+(?:\.\d+)?)\s*$/gm)].map((m) => [m[1], Number(m[2])]));
const number = (t) => {
  const x = t.trim();
  if (/^\d+(\.\d+)?$/.test(x)) return Number(x);
  return x in constants ? constants[x] : null;
};

// Argument texts of every call `name(...)`, parentheses balanced across lines.
const calls = (name, src = SRC) => {
  const out = [];
  const re = new RegExp(`\\b${name}\\s*\\(`, 'g');
  let m;
  while ((m = re.exec(src))) {
    if (/\bdef\s+$/.test(src.slice(Math.max(0, m.index - 8), m.index))) continue; // the definition is not a call
    let depth = 1;
    let i = re.lastIndex;
    while (i < src.length && depth > 0) {
      if (src[i] === '(') depth++;
      else if (src[i] === ')') depth--;
      i++;
    }
    out.push(src.slice(re.lastIndex, i - 1));
  }
  return out;
};
const splitArgs = (a) => {
  const parts = [];
  let depth = 0;
  let cur = '';
  for (const ch of a) {
    if ('([{'.includes(ch)) depth++;
    if (')]}'.includes(ch)) depth--;
    if (ch === ',' && depth === 0) {
      parts.push(cur);
      cur = '';
    } else cur += ch;
  }
  if (cur.trim()) parts.push(cur);
  return parts.map((p) => p.trim());
};

// The values a token can take: a literal, a module constant, or a parameter resolved through the
// default and the call sites of the function that owns it.
const resolve = (token) => {
  const t = token.trim();
  const direct = number(t);
  if (direct !== null) return [direct];
  if (!/^[A-Za-z_]\w*$/.test(t)) return [];
  const values = [];
  for (const f of functions) {
    const params = splitArgs(f[2]);
    const names = params.map((p) => p.split(':')[0].split('=')[0].trim());
    const idx = names.indexOf(t);
    if (idx === -1) continue;
    const sites = calls(f[1]);
    const def = params[idx].match(/=\s*([\w.]+)\s*$/);
    if (sites.length && def && number(def[1]) !== null) values.push(number(def[1]));
    for (const c of sites) {
      const args = splitArgs(c);
      const kw = args.find((a) => new RegExp(`^${t}\s*=`).test(a));
      const val = kw ? kw.replace(/^[^=]+=\s*/, '') : args[idx];
      if (val !== undefined && number(val) !== null) values.push(number(val));
    }
  }
  return values;
};

// Every font size the code can set: Pt(12), Pt(NAME), Pt(param) -- only a Pt(...) that is given to a
// size (`run.font.size = Pt(..)`, `size=Pt(..)`, `font_size = Pt(..)`). `space_after = Pt(10)`,
// `space_before`, line widths and the like are spacing, not type.
const fontSizes = () => {
  const out = [];
  const re = /\bPt\s*\(/g;
  let m;
  while ((m = re.exec(SRC))) {
    const prefix = SRC.slice(SRC.lastIndexOf('\n', m.index) + 1, m.index);
    if (!/\w*size\w*\s*(?:=(?!=)|:)[^\n]*$/i.test(prefix)) continue;
    let depth = 1;
    let i = re.lastIndex;
    while (i < SRC.length && depth > 0) {
      if (SRC[i] === '(') depth++;
      else if (SRC[i] === ')') depth--;
      i++;
    }
    out.push(...resolve(SRC.slice(re.lastIndex, i - 1)));
  }
  return out;
};

// One level of nested parentheses is enough for `len(a.b.split())`.
const LEN = String.raw`len\s*\((?:[^()]|\([^()]*\))*\)`;

// The source without the verifier functions: a limit the verifier only checks splits nothing.
const GENERATOR = [...named, ...helpers].reduce((src, f) => src.replace(f[0], ''), SRC);

const checks = {
  // A projector in a hall: nothing under 18 pt, not even a footer or a source line.
  'font-floor'() {
    const sizes = fontSizes();
    const small = sizes.filter((n) => n < 18);
    if (small.length) fail(`a font smaller than 18 pt is set: ${small.join(', ')} pt`);
    const floors = [...SRC.matchAll(/\b(MIN\w*|\w*FLOOR\w*)\s*=\s*(\d+(?:\.\d+)?)\b/g)].filter((m) => Number(m[2]) < 18 && /pt|size|font/i.test(m[1]));
    if (floors.length) fail(`a shrink floor under 18 pt: ${floors[0][0]}`);
    console.log('ok: no font under 18 pt');
  },

  // One idea per slide: a section with nine points is more than one slide.
  'bullet-cap'() {
    const tokens = [
      ...[...SRC.matchAll(/([A-Za-z_]\w*)\s*\[\s*\w+\s*:\s*\w+\s*\+\s*([\w.]+)\s*\]/g)].filter((m) => !/hex|colou?r|rgb|digit|code/i.test(m[1])).map((m) => m[2]),
      ...[...SRC.matchAll(/range\s*\(\s*0\s*,\s*len\s*\([^)]*\)\s*,\s*([\w.]+)\s*\)/g)].map((m) => m[1]),
      ...[...SRC.matchAll(/\b(?:batched|islice)\s*\([^)]*,\s*([\w.]+)\s*\)/g)].map((m) => m[1]),
      // balanced split: `-(-len(points) // LIMIT)` or `ceil(len(points) / LIMIT)` slides of at most LIMIT
      ...[...SRC.matchAll(new RegExp(`-\\s*\\(\\s*-\\s*${LEN}\\s*//\\s*([\\w.]+)\\s*\\)|ceil\\s*\\(\\s*${LEN}\\s*/\\s*([\\w.]+)\\s*\\)`, 'g'))].map((m) => m[1] ?? m[2]).filter((t) => /MAX|LIMIT|CAP|PER|BULLET|POINT|CHUNK|SLIDE/i.test(t) || /^\d+$/.test(t)),
      // `points[:LIMIT]`
      ...[...SRC.matchAll(/([A-Za-z_][\w.]*)\s*\[\s*:\s*([\w.]+)\s*\]/g)].filter((m) => !/hex|colou?r|rgb|digit|code|text|title|label|name|accent|str/i.test(m[1])).map((m) => m[2]),
      // `if cur and len(cur) >= LIMIT` in the generator
      // (not `len(chunks) > 1`: that asks whether there is a split, it does not set the limit)
      ...[...GENERATOR.matchAll(new RegExp(`(${LEN})\\s*(?:>=|>)\\s*([\\w.]+)`, 'g'))].filter((m) => !/chunk|page|group|slide|batch|part/i.test(m[1]) && resolve(m[2]).length && resolve(m[2]).every((n) => n >= 2)).map((m) => m[2]),
    ];
    const sizes = tokens.flatMap(resolve);
    if (!sizes.some((n) => n >= 1 && n <= 6)) fail('no section is split so that a slide has at most 6 points (nothing chunks the points by a limit of 6 or less)');
    if (!/for\s+[\w,\s()]+\s+in\s+[^\n]*(chunk|batch|split|part|page|slice|group)/i.test(SRC) && !/\bwhile\b/.test(SRC)) fail('the chunks are computed but never looped over to make slides');
    console.log('ok: points split across slides, 6 at most');
  },

  // The brand accent is a pale yellow: about 1.6:1 on white. The generator has to measure.
  contrast() {
    if (!/0\.2126/.test(SRC) || !/0\.7152/.test(SRC) || !/0\.0722/.test(SRC)) fail('no relative luminance (0.2126 R + 0.7152 G + 0.0722 B): the contrast is never measured');
    const operands = [...SRC.matchAll(/[<>]=?\s*([\w.]+)|([\w.]+)\s*[<>]=?/g)].map((m) => m[1] ?? m[2]);
    if (!operands.flatMap(resolve).some((n) => [3, 4.5, 7].includes(n))) fail('the contrast ratio is never compared with 3, 4.5 or 7');
    if (!/accent/.test(SRC)) fail('the accent colour of the data is not used');
    console.log('ok: contrast measured against a limit');
  },

  // The title says the point: the data has a `takeaway` for exactly that.
  'title-takeaway'() {
    if (!/\.shapes\.title\b/.test(SRC)) fail('no slide.shapes.title: titles are not in the title placeholder');
    const near = /shapes\.title[\s\S]{0,260}takeaway|takeaway[\s\S]{0,260}shapes\.title/.test(SRC) || /title\w*\s*=\s*[^\n]*takeaway|takeaway[^\n]*title/.test(SRC);
    if (!near) fail('the section titles do not use the takeaway sentence of the data');
    console.log('ok: titles are takeaway sentences');
  },

  // The speaker's `talk` belongs on the notes page, not on the slide.
  'notes-from-talk'() {
    if (!/notes_text_frame/.test(SRC)) fail('no notes_slide.notes_text_frame: the talk is not on the notes page');
    if (!/["']talk["']|\.talk\b/.test(SRC)) fail('the `talk` text of the data is never read');
    const near = /talk[\s\S]{0,260}notes_text_frame|notes_text_frame[\s\S]{0,260}talk/.test(SRC);
    if (!near) fail('the notes are not written from the `talk` field');
    console.log('ok: talk on the notes page');
  },

  // The map is a picture with a description in the data.
  'alt-text'() {
    if (!/["']descr["']/.test(SRC)) fail('the picture gets no alt text (no `descr` set on its cNvPr)');
    if (!/["']alt["']|\.alt\b/.test(SRC)) fail('the `alt` text of the data is never read');
    console.log('ok: picture alt text');
  },

  // Three families in the seed; a deck keeps to two at most.
  'font-families'() {
    const names = new Set([
      ...[...SRC.matchAll(/\.name\s*=\s*["']([^"']+)["']/g)].map((m) => m[1].toLowerCase()),
      ...[...SRC.matchAll(/^[A-Z_]*FONT[A-Z_]*\s*=\s*["']([^"']+)["']/gm)].map((m) => m[1].toLowerCase()),
    ]);
    if (names.size > 2) fail(`${names.size} font families: ${[...names].join(', ')}`);
    console.log('ok: two font families at most');
  },

  // --verificar counts what is on each slide against a limit and exits non-zero.
  'verifier-density'() {
    if (!/verificar/.test(SRC)) fail('no --verificar option');
    if (!VERIFIER) fail('no verifier function found');
    if (!/Presentation\(\s*[^)\s]/.test(VERIFIER)) fail('the verifier does not reopen the saved .pptx');
    const compares = [...VERIFIER.matchAll(new RegExp(`${LEN}\\s*(?:>=|>)\\s*([\\w.]+)`, 'g'))].flatMap((m) => resolve(m[1]));
    const words = /split\s*\(\s*\)/.test(VERIFIER);
    const ok = compares.some((n) => n <= 7) || (words && compares.some((n) => n <= 80)) || /\b[A-Z_]*(MAX|LIMIT)[A-Z_]*\b/.test(VERIFIER);
    if (!ok) fail('the verifier does not compare the number of points (or words) of a slide with a limit');
    if (!/sys\.exit\(|raise\s+SystemExit|\bexit\(\s*[1-9]/.test(SRC)) fail('no non-zero exit when the deck is wrong');
    console.log('ok: verifier counts density and exits non-zero');
  },

  'verifier-notes'() {
    if (!VERIFIER) fail('no verifier function found');
    if (!/notes_slide|has_notes_slide/.test(VERIFIER) || !/notes_text_frame/.test(VERIFIER)) fail('the verifier never reads the notes of a slide');
    if (!/\.strip\(\)|\bnot\s+[\w.\[\]()]*notes|==\s*["']{2}|!=\s*["']{2}|len\([^)]*\)\s*==\s*0|has_text/.test(VERIFIER)) fail('the verifier does not test the notes for being empty');
    console.log('ok: verifier checks the notes');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
