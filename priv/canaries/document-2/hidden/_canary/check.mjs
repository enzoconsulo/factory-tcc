// Hidden criteria for the coworking manual generator (python-docx). Static checks over the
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
if (!/docx/.test(SRC)) fail('no python-docx code found');

// Argument text of every call matching re, balanced over parentheses (calls split over lines too).
const callArgs = (re) => {
  const out = [];
  for (const m of SRC.matchAll(re)) {
    let depth = 1;
    let i = m.index + m[0].length;
    const from = i;
    for (; i < SRC.length && depth > 0; i += 1) {
      if (SRC[i] === '(') depth += 1;
      else if (SRC[i] === ')') depth -= 1;
    }
    out.push(SRC.slice(from, i - 1));
  }
  return out;
};

// The verifier: functions named verify/check/validate/audit plus the helpers they call, else the code after "verificar".
const functions = [...SRC.matchAll(/^(?:async\s+)?def\s+(\w+)\s*\([^)]*\)[^\n]*:\n((?:[ \t]+[^\n]*\n|\n)*)/gm)];
const named = functions.filter((m) => /verif|check|valid|audit/i.test(m[1]));
const helpers = functions.filter((f) => !named.includes(f) && named.some((n) => new RegExp(`\\b${f[1]}\\s*\\(`).test(n[2])));
let VERIFIER = [...named, ...helpers].map((m) => m[2]).join('\n');
if (!VERIFIER) {
  const i = SRC.search(/verificar/);
  VERIFIER = i === -1 ? '' : SRC.slice(i);
}
const needVerifier = () => {
  if (!/verificar/.test(SRC)) fail('no --verificar option');
  if (!/Document\(\s*[^)\s]/.test(VERIFIER)) fail('the verifier does not reopen the saved .docx with Document(path)');
};

const lastArgIs = (c, n) => new RegExp(`(^|,)\\s*(level\\s*=\\s*)?${n}\\s*$`).test(c.trim()) || new RegExp(`\\blevel\\s*=\\s*${n}\\b`).test(c);

const checks = {
  headings() {
    const calls = callArgs(/\badd_heading\(/g);
    if (!calls.some((c) => lastArgIs(c, 0)) && !/["']Title["']/.test(SRC)) fail('the document title is not a Title (add_heading(..., 0) or the "Title" style)');
    if (!calls.some((c) => lastArgIs(c, 1)) && !/["']Heading 1["']/.test(SRC)) fail('the sections are not Heading 1');
    if (/\.bold\s*=\s*True/.test(SRC) && /Pt\(\s*(1[4-9]|[2-9]\d)\s*\)/.test(SRC)) fail('a heading is faked with bold text in a large font');
    console.log('ok: real headings');
  },

  'list-styles'() {
    if (!/["']List Bullet["']/.test(SRC)) fail('no "List Bullet" style for the bullets');
    if (!/["']List Number["']/.test(SRC)) fail('no "List Number" style for the steps');
    if (/["']\u2022\s*["']\s*\+|f["']\u2022|["']\u2022 |["']- ["']\s*\+|add_paragraph\(\s*f?["'][-*\u2013]\s/.test(SRC)) fail('a bullet character is typed into the text');
    if (/add_paragraph\(\s*f?["']\s*(\{[^}]*\}|\d+)[.)]\s|["']\d+[.)]\s*["']\s*\+/.test(SRC)) fail('the step numbers are typed into the text');
    console.log('ok: list styles for bullets and steps');
  },

  table() {
    const calls = callArgs(/\badd_table\(/g);
    if (calls.length === 0) fail('the rates table is never added');
    if (!calls.every((c) => /style\s*=/.test(c)) && !/\.style\s*=/.test(SRC)) fail('add_table without a style');
    if (!/\[\s*["']table["']\s*\]|\.get\(\s*["']table["']/.test(SRC)) fail('the table does not come from the data ("table")');
    if (!/\.cell\(|\.cells\b|\.add_row\(|\.rows\b/.test(SRC)) fail('no cell or row is ever filled');
    if (!/\[\s*["']header["']\s*\]|\.get\(\s*["']header["']/.test(SRC)) fail('the header row is not read from the data');
    console.log('ok: styled table filled from the data');
  },

  'props-from-data'() {
    const names = ['core_properties', ...[...SRC.matchAll(/^\s*(\w+)\s*=\s*[\w.]*core_properties\s*$/gm)].map((m) => m[1])];
    for (const field of ['title', 'author', 'subject']) {
      const hit = names.map((n) => new RegExp(`\\b${n}\\.${field}\\s*=(?!=)\\s*([^\\n]*)`).exec(SRC)).find(Boolean);
      if (!hit) fail(`core_properties.${field} is not set`);
      if (/^["']/.test(hit[1].trim())) fail(`core_properties.${field} is a constant string, not read from the data`);
    }
    console.log('ok: properties assigned from the data');
  },

  'style-font'() {
    const target = '(?:styles\\[\\s*["\']Normal["\']\\s*\\]|\\bnormal|\\bstyle)';
    const set = (f) => new RegExp(`${target}\\.font\\.${f}\\s*=`).test(SRC);
    if (!set('name') || !set('size')) fail('the font name and size are not both set on the Normal style');
    for (const m of SRC.matchAll(/^\s*([\w.\[\]"' ]+)\.font\.(name|size)\s*=/gm)) {
      if (!/style|normal/i.test(m[1])) fail(`${m[1].trim()}.font.${m[2]}: the font is set on a run instead of the style`);
    }
    console.log('ok: font on the style');
  },

  'annex-break'() {
    if (!/\.add_page_break\(/.test(SRC) && !/WD_BREAK\.PAGE|page_break_before\s*=\s*True/.test(SRC)) fail('the annex is not started with a page break');
    if (/add_paragraph\(\s*(["']{2}|["']\\n["']|\s*)\)/.test(SRC)) fail('empty paragraphs are used as spacing');
    if (!/annex/.test(SRC)) fail('the annex is never written');
    console.log('ok: annex after a real page break');
  },

  'seal-width'() {
    const calls = callArgs(/\badd_picture\(/g);
    if (calls.length === 0) fail('the seal is never added');
    for (const c of calls) {
      if (!/width\s*=|,\s*(Inches|Cm|Mm|Pt|Emu)\(/.test(c)) fail('add_picture with no width: the seal enters at native size');
      if (/height\s*=/.test(c)) fail('add_picture with width and height distorts the seal');
    }
    console.log('ok: seal sized by width only');
  },

  encoding() {
    const opens = callArgs(/\bopen\(/g).filter((a) => !/["'][rwa]b["']/.test(a));
    const texts = [...callArgs(/\bread_text\(/g), ...callArgs(/\bwrite_text\(/g)];
    if (opens.length + texts.length === 0) fail('no text file is read or written');
    for (const a of [...opens, ...texts]) if (!/encoding\s*=\s*["']utf-?8/i.test(a)) fail(`a text read or write without encoding="utf-8": (${a.trim().slice(0, 50)})`);
    if (!/\.md["']/.test(SRC)) fail('the Markdown copy is never written');
    console.log('ok: UTF-8 named everywhere');
  },

  'verify-structure'() {
    needVerifier();
    if (!/style\.name|\.style\b/.test(VERIFIER) || !/Heading/.test(VERIFIER)) fail('the verifier does not look at paragraph styles');
    if (!/List Bullet/.test(VERIFIER) || !/List Number/.test(VERIFIER)) fail('the verifier does not count the bullets and the steps by style');
    if (!/\blen\(|==|!=|count\(/.test(VERIFIER)) fail('the verifier compares nothing');
    console.log('ok: verifier compares structure with the data');
  },

  'verify-meta-table'() {
    needVerifier();
    if (!/core_properties/.test(VERIFIER)) fail('the verifier does not read the properties back');
    if (!/\.tables\b/.test(VERIFIER)) fail('the verifier does not read the table back (doc.tables)');
    console.log('ok: verifier checks the properties and the table');
  },

  'verify-exit'() {
    needVerifier();
    if (!/lorem|todo|xxx|\bpreencher|template/i.test(VERIFIER)) fail('the verifier does not look for leftover template text');
    if (!/sys\.exit\(|raise\s+SystemExit|\bexit\(\s*[1-9]|parser\.error\(/.test(SRC)) fail('no non-zero exit when the document is wrong');
    console.log('ok: verifier rejects leftovers and exits non-zero');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
