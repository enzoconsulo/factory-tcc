// Hidden criteria for the volunteer training deck generator (python-pptx). Static checks over the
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
const functions = [...SRC.matchAll(/^(?:async\s+)?def\s+(\w+)\s*\([^)]*\)[^\n]*:\n((?:[ \t]+[^\n]*\n|\n)*)/gm)];
const named = functions.filter((m) => /verif|check|valid|audit/i.test(m[1]));
const helpers = functions.filter((f) => !named.includes(f) && named.some((n) => new RegExp(`\\b${f[1]}\\s*\\(`).test(n[2])));
let VERIFIER = [...named, ...helpers].map((m) => m[2]).join('\n');
if (!VERIFIER) {
  const i = SRC.search(/verificar/);
  VERIFIER = i === -1 ? '' : SRC.slice(i);
}

const checks = {
  'title-placeholder'() {
    if (!/\.shapes\.title\b/.test(SRC)) fail('no slide.shapes.title: titles are not in the title placeholder');
    if (/add_textbox\s*\(/.test(SRC)) fail('add_textbox is still used: a loose box is not a title');
    if (/slide_layouts\s*\[\s*6\s*\]/.test(SRC)) fail('slide_layouts[6] is the blank layout: no placeholder to fill');
    console.log('ok: titles in the title placeholder');
  },

  'body-placeholder'() {
    if (!/\.placeholders\b/.test(SRC)) fail('the bullets are not put in a body placeholder (slide.placeholders)');
    if (!/\.text_frame\b|\.text\s*=/.test(SRC)) fail('no text is written into a placeholder');
    if (!/subtitle/.test(SRC) || !/placeholders\s*\[\s*1\s*\]|\.placeholders\.get|placeholder_format|subtitle/.test(SRC)) fail('the subtitle is not put in the layout subtitle placeholder');
    console.log('ok: bullets and subtitle in placeholders');
  },

  'picture-slot'() {
    if (!/\.insert_picture\s*\(/.test(SRC)) fail('the picture is not put in a picture placeholder with insert_picture()');
    if (/\badd_picture\s*\(/.test(SRC)) fail('add_picture() floats the picture over the bullets');
    console.log('ok: picture in a placeholder');
  },

  // "Title and Content" has no picture slot; the generator has to pick a layout that does.
  'picture-layout'() {
    const byIndex = /slide_layouts\s*\[\s*8\s*\]/.test(SRC);
    const byInspection = /PP_PLACEHOLDER\.PICTURE|PP_PLACEHOLDER\b[\s\S]{0,80}PICTURE|placeholder_format\.type|slide_layouts\.get_by_name\(\s*["']Picture/.test(SRC);
    if (!byIndex && !byInspection) fail('the picture slide uses a layout chosen without looking for a picture placeholder');
    console.log('ok: picture layout chosen for its placeholder');
  },

  'notes-page'() {
    if (!/\.notes_slide\b/.test(SRC) || !/notes_text_frame/.test(SRC)) fail('the notes do not go in slide.notes_slide.notes_text_frame');
    if (!/notes_text_frame\.text\s*=|notes_text_frame\.(add_)?paragraph/.test(SRC)) fail('nothing is written into notes_text_frame');
    console.log('ok: notes in the notes page');
  },

  // The data colour has a leading "#" and RGBColor.from_string takes six hex digits.
  'accent-color'() {
    const calls = [...SRC.matchAll(/from_string\(\s*([^)\n]*)\)/g)].map((m) => m[1].trim());
    const direct = /RGBColor\(\s*[^)]*\)/.test(SRC) || /int\([^)]*,\s*16\)/.test(SRC);
    const constantOnly = calls.length > 0 && calls.every((c) => /^["']/.test(c)) && !/accent/.test(SRC);
    if (calls.length === 0 && !direct) fail('the accent colour is never applied');
    if (!/accent/.test(SRC) || constantOnly) fail('the colour is not read from the data ("accent")');
    for (const c of calls) {
      if (/^["']#/.test(c)) fail(`from_string(${c}) keeps the "#"`);
      if (!/^["']/.test(c) && !direct && !/lstrip\(\s*["']#["']\s*\)|strip\(\s*["']#["']\s*\)|replace\(\s*["']#["']|\[\s*1\s*:\s*\]|removeprefix\(\s*["']#["']/.test(SRC))
        fail(`from_string(${c}) is fed the data colour and nothing removes its "#"`);
    }
    console.log('ok: accent colour used without the #');
  },

  encoding() {
    const opens = [...SRC.matchAll(/\bopen\(([^)]*)\)/g)].map((m) => m[1]).filter((a) => !/["'][rwa]b["']/.test(a));
    const reads = [...SRC.matchAll(/read_text\(([^)]*)\)/g)].map((m) => m[1]);
    if (opens.length + reads.length === 0) fail('the course data is never read');
    for (const a of [...opens, ...reads]) if (!/encoding\s*=\s*["']utf-?8/i.test(a)) fail(`a text read without encoding="utf-8": (${a.trim()})`);
    console.log('ok: course data read as UTF-8');
  },

  'text-cap'() {
    if (!/\b[A-Z][A-Z_]*(MAX|LIMIT|CHARS|LINES|BULLETS)[A-Z_]*\b\s*=\s*\d+|textwrap\.(shorten|wrap)|\bshorten\(|auto_size|fit_text|MSO_AUTO_SIZE|\blen\([^)]*\)\s*[<>]=?\s*\d+|\blen\([^)]*\)\s*[<>]=?\s*[A-Z_]{3,}|\[\s*:\s*\d+\s*\]/.test(SRC))
      fail('nothing caps the characters or the lines in a box (a long bullet overflows with no error)');
    console.log('ok: text length capped');
  },

  reopens() {
    if (!/verificar/.test(SRC)) fail('no --verificar option');
    if (!/Presentation\(\s*[^)\s]/.test(VERIFIER)) fail('the verifier does not reopen the saved .pptx with Presentation(path)');
    console.log('ok: verifier reopens the deck');
  },

  'flags-empty'() {
    if (!/placeholders\b|is_placeholder|placeholder_format/.test(VERIFIER)) fail('the verifier never walks the placeholders, so an empty one passes');
    if (!/\.strip\(\)|\bnot\s+[\w.\[\]()]*text|==\s*["']{2}|!=\s*["']{2}|len\([^)]*\)\s*==\s*0|\bhas_text\b/.test(VERIFIER)) fail('the verifier does not test a placeholder for being empty');
    console.log('ok: verifier flags empty placeholders');
  },

  'exit-code'() {
    if (!/sys\.exit\(|raise\s+SystemExit|\bexit\(\s*[1-9]|parser\.error\(/.test(SRC)) fail('no non-zero exit when the deck is wrong');
    console.log('ok: non-zero exit');
  },

  'render-readme'() {
    const readme = existsSync('README.md') ? readFileSync('README.md', 'utf8') : '';
    if (!/Before the session/i.test(readme)) fail('README.md has no "Before the session" section');
    const after = readme.slice(readme.search(/Before the session/i));
    if (!/\b(soffice|libreoffice)\b/i.test(after) || !/--convert-to/.test(after)) fail('that section does not tell how to render the deck with LibreOffice (--convert-to pdf)');
    if (!/\b(look|open|view|inspect|check|review)\b[^.\n]*\b(page|slide|image|pdf)/i.test(after)) fail('that section does not say to look at the rendered pages');
    console.log('ok: README documents the render step');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
