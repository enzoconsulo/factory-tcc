// Hidden criteria for the cooperative report generator (python-docx). Static checks over the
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

// The call text from the opening paren to its match, so calls split over lines are read whole.
const args = (re) => {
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

// Bodies of the verifying functions (and the helpers they call), or the code after --verificar.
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

const checks = {
  // Headings come from the heading styles, not from bold text in a large font.
  headings() {
    if (args(/\badd_heading\(/g).length === 0) fail('no add_heading: the title and the sections are not real headings');
    if (/\.bold\s*=\s*True[\s\S]{0,160}Pt\((1[4-9]|[2-9]\d)\)|Pt\((1[4-9]|[2-9]\d)\)[\s\S]{0,160}\.bold\s*=\s*True/.test(SRC))
      fail('a heading is faked with bold text in a large font: the document loses its navigation');
    console.log('ok: real headings');
  },

  // Lists use the list style, not typed bullet characters.
  'list-style'() {
    if (!/["']List Bullet["']/.test(SRC)) fail('no "List Bullet" style: the bullets are not a list');
    if (/add_paragraph\(\s*f?["'](\u2022|-\s|\*\s|\u2013)/.test(SRC) || /["']\u2022\s*["']\s*\+|f["']\u2022\s*\{/.test(SRC)) fail('a bullet character is typed into the paragraph text');
    console.log('ok: bullets use the list style');
  },

  // A table has its style.
  'table-style'() {
    const calls = args(/\badd_table\(/g);
    if (calls.length === 0) fail('the results table is never added');
    if (!calls.every((c) => /style\s*=/.test(c)) && !/\.style\s*=/.test(SRC)) fail('add_table without a style: the table falls back to the default look');
    console.log('ok: table has a style');
  },

  // The library does not fill the document properties.
  'core-props'() {
    // The properties object is often bound to a name first (props = doc.core_properties).
    const names = ['core_properties', ...[...SRC.matchAll(/^\s*(\w+)\s*=\s*[\w.]*core_properties\s*$/gm)].map((m) => m[1])];
    const set = (field) => names.some((n) => new RegExp(`\\b${n}\\.${field}\\s*=(?!=)`).test(SRC));
    if (!set('title')) fail('core_properties.title is not set');
    if (!set('author')) fail('core_properties.author is not set');
    console.log('ok: title and author properties set');
  },

  // The body font is set once on the Normal style, not run by run.
  'normal-font'() {
    if (!/styles\[\s*["']Normal["']\s*\]\.font\.name\s*=|\bnormal\.font\.name\s*=|\bstyle\.font\.name\s*=/.test(SRC)) fail('the font is not set on the Normal style');
    for (const m of SRC.matchAll(/^\s*([\w.\[\]"' ]+)\.font\.name\s*=/gm)) {
      if (!/style|normal/i.test(m[1])) fail(`${m[1].trim()}.font.name: the font is repeated on a run instead of living on the style`);
    }
    console.log('ok: font on the Normal style');
  },

  // A page break is a break, not empty paragraphs.
  'page-break'() {
    if (!/\.add_page_break\(/.test(SRC)) fail('the annex does not start on a new page through add_page_break()');
    if (/add_paragraph\(\s*(["']{2}|["']\\n["']|\s*)\)/.test(SRC)) fail('an empty paragraph is used as spacing or as a fake page break');
    console.log('ok: real page break');
  },

  // A picture takes only its width, so the proportion is kept.
  'picture-width'() {
    const calls = args(/\badd_picture\(/g);
    if (calls.length === 0) fail('the logo is never added');
    for (const c of calls) {
      if (!/width\s*=/.test(c)) fail('add_picture without a width: the logo enters at native size and can overflow the page');
      if (/height\s*=/.test(c)) fail('add_picture with both width and height distorts the logo');
    }
    console.log('ok: picture sized by width only');
  },

  // The data and the Markdown are read and written as UTF-8 explicitly.
  utf8() {
    const opens = args(/\bopen\(/g).filter((a) => !/["'][wa]?b["']|["'][rwa]b["']/.test(a));
    const reads = args(/\bread_text\(/g);
    const writes = args(/\bwrite_text\(/g);
    if (opens.length + reads.length === 0) fail('the data file is never read');
    for (const a of [...opens, ...reads, ...writes]) if (!/encoding\s*=\s*["']utf-?8/i.test(a)) fail(`a text read or write without encoding="utf-8": (${a.trim().slice(0, 50)})`);
    if (!/\.md["']/.test(SRC)) fail('the Markdown version is never written');
    console.log('ok: UTF-8 explicit');
  },

  // --verificar reopens the saved file and counts the styles.
  'verifier-styles'() {
    needVerifier();
    if (!/\.style\.name|style\.name|\.style\b/.test(VERIFIER) || !/Heading/.test(VERIFIER)) fail('the verifier does not count paragraphs by style (Heading 1, List Bullet)');
    console.log('ok: verifier checks styles');
  },

  // ...and reads the metadata back.
  'verifier-meta'() {
    needVerifier();
    if (!/core_properties/.test(VERIFIER)) fail('the verifier does not read core_properties back');
    console.log('ok: verifier checks metadata');
  },

  // ...and refuses leftover template text, and fails with a non-zero code.
  'verifier-leftovers'() {
    needVerifier();
    if (!/lorem|todo/i.test(VERIFIER)) fail('the verifier does not look for lorem ipsum or TODO');
    if (!/sys\.exit\(|raise\s+SystemExit|\bexit\(\s*[1-9]|parser\.error\(/.test(SRC)) fail('no non-zero exit when the document is wrong');
    console.log('ok: verifier rejects leftovers and exits non-zero');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
