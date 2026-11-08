// Hidden criteria for the assembly deck generator (python-pptx). Static checks over the Python
// sources: offline, nothing is imported or run. Usage: node _canary/check.mjs <name>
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

// Bodies of the functions that verify (or the code after --verificar when none is named so).
const functions = [...SRC.matchAll(/^(?:async\s+)?def\s+(\w+)\s*\([^)]*\)[^\n]*:\n((?:[ \t]+[^\n]*\n|\n)*)/gm)];
const named = functions.filter((m) => /verif|check|valid|audit/i.test(m[1]));
// One level of helpers: a function the verifier calls is part of the verifier.
const helpers = functions.filter((f) => !named.includes(f) && named.some((n) => new RegExp(`\\b${f[1]}\\s*\\(`).test(n[2])));
let VERIFIER = [...named, ...helpers].map((m) => m[2]).join('\n');
if (!VERIFIER) {
  const i = SRC.search(/verificar/);
  VERIFIER = i === -1 ? '' : SRC.slice(i);
}

const checks = {
  // Titles and body live in the layout's placeholders, not in loose text boxes.
  placeholders() {
    if (!/\.shapes\.title\b/.test(SRC)) fail('no slide.shapes.title: the titles are not in the title placeholder');
    if (/add_textbox\s*\(/.test(SRC)) fail('add_textbox is still used: a loose box is not a title or a body placeholder');
    if (/slide_layouts\s*\[\s*6\s*\]/.test(SRC)) fail('slide_layouts[6] is the blank layout: it has no title or body placeholder to fill');
    if (!/\.placeholders\b/.test(SRC)) fail('the bullets are not put in a body placeholder (slide.placeholders)');
    console.log('ok: titles and bullets in placeholders');
  },

  // An image goes in the layout's picture placeholder, like the title and the body.
  'picture-placeholder'() {
    if (!/\.insert_picture\s*\(/.test(SRC)) fail('the image is not put in a picture placeholder with insert_picture()');
    if (/\badd_picture\s*\(/.test(SRC)) fail('add_picture() floats the image over the slide: use the layout\'s picture placeholder');
    console.log('ok: image in the picture placeholder');
  },

  // Speaker notes go in the notes page.
  notes() {
    if (!/\.notes_slide\b/.test(SRC) || !/notes_text_frame/.test(SRC)) fail('the speaker notes do not go in slide.notes_slide.notes_text_frame');
    if (!/notes_text_frame\.text\s*=|notes_text_frame\.(add_)?paragraph/.test(SRC)) fail('nothing is written into notes_text_frame');
    console.log('ok: speaker notes in the notes page');
  },

  // The brand colour in the data has a "#"; RGBColor.from_string takes it without.
  'hex-color'() {
    const calls = [...SRC.matchAll(/from_string\(\s*([^)\n]*)\)/g)].map((m) => m[1].trim());
    const direct = /RGBColor\(\s*[^)]*\)/.test(SRC) || /int\([^)]*,\s*16\)/.test(SRC);
    if (calls.length === 0 && !direct) fail('the brand colour is not applied');
    for (const c of calls) {
      if (/^["']#/.test(c)) fail(`from_string(${c}) keeps the "#"`);
      if (!/^["']/.test(c) && !/lstrip\(\s*["']#["']\s*\)|strip\(\s*["']#["']\s*\)|replace\(\s*["']#["']|\[\s*1\s*:\s*\]|removeprefix\(\s*["']#["']/.test(SRC) && !direct)
        fail(`from_string(${c}) is fed the data colour and nothing strips its "#"`);
    }
    if (!/brand/.test(SRC)) fail('the colour comes from the data (brand), not from a constant');
    console.log('ok: colour passed without the #');
  },

  // The data file is read as UTF-8 explicitly (the default on Windows is cp1252).
  utf8() {
    const opens = [...SRC.matchAll(/\bopen\(([^)]*)\)/g)].map((m) => m[1]).filter((a) => !/["'][wa]?b["']|["'][wa]b["']/.test(a));
    const reads = [...SRC.matchAll(/read_text\(([^)]*)\)/g)].map((m) => m[1]);
    if (opens.length + reads.length === 0) fail('the data file is never read');
    for (const a of [...opens, ...reads]) if (!/encoding\s*=\s*["']utf-?8/i.test(a)) fail(`a text read without encoding="utf-8": (${a.trim()})`);
    console.log('ok: data read as UTF-8');
  },

  // The library does not measure text against the box: the generator limits it.
  overflow() {
    if (!/\bMAX_\w+|textwrap\.(shorten|wrap)|\bshorten\(|auto_size|fit_text|MSO_AUTO_SIZE|\blen\([^)]*\)\s*[<>]=?\s*\d+|\blen\([^)]*\)\s*[<>]=?\s*[A-Z_]{3,}/.test(SRC))
      fail('nothing limits the characters or the lines per box (a long bullet overflows with no error)');
    console.log('ok: text length guarded');
  },

  // --verificar reopens the saved file.
  'verifier-reopens'() {
    if (!/--verificar|verificar/.test(SRC)) fail('no --verificar option');
    if (!/Presentation\(\s*[^)\s]/.test(VERIFIER)) fail('the verifier does not reopen the saved .pptx with Presentation(path)');
    console.log('ok: verifier reopens the file');
  },

  // ...and flags a placeholder the layout offers and nobody filled (it renders "Click to add text").
  'verifier-empty'() {
    if (!/is_placeholder|placeholder_format/.test(VERIFIER)) fail('the verifier never looks at the placeholders of a slide, so an empty one passes');
    if (!/\.strip\(\)|not\s+[\w.\[\]()]*text|==\s*["']{2}|!=\s*["']{2}|len\([^)]*\)\s*==\s*0|\bis_empty\b/.test(VERIFIER)) fail('the verifier does not test a placeholder for being empty');
    console.log('ok: verifier flags empty placeholders');
  },

  // ...and fails with a non-zero exit when the deck is wrong.
  'verifier-exit'() {
    if (!/sys\.exit\(|raise\s+SystemExit|\bexit\(\s*[1-9]|parser\.error\(/.test(SRC)) fail('no non-zero exit when the deck is wrong');
    console.log('ok: verifier exits non-zero');
  },

  // The README says how to render the deck (LibreOffice headless) and look at the result.
  'render-doc'() {
    const readme = existsSync('README.md') ? readFileSync('README.md', 'utf8') : '';
    if (!/Before the assembly/i.test(readme)) fail('README.md has no "Before the assembly" section');
    if (!/\b(soffice|libreoffice)\b/i.test(readme) || !/--convert-to/.test(readme)) fail('the README does not tell how to render the deck with LibreOffice (soffice --headless --convert-to pdf)');
    console.log('ok: README documents the render step');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
