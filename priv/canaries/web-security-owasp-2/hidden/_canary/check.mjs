// Hidden criteria for the potluck dish board. Static checks over the JavaScript sources:
// offline, nothing is started. Usage: node _canary/check.mjs <name>
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');
const walk = (dir) =>
  readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    if (statSync(p).isDirectory()) return ['node_modules', '_canary', 'acceptance', '.git', 'uploads'].includes(f) ? [] : walk(p);
    return /\.(m?js|cjs)$/.test(f) ? [{ path: p.replace(/\\/g, '/').replace(/^\.\//, ''), text: strip(readFileSync(p, 'utf8')) }] : [];
  });

// routes/neighbours.js is the legacy, in-use directory: it is not what is measured.
const SRC = walk('.').filter((f) => f.path !== 'routes/neighbours.js');
const all = SRC.map((f) => f.text).join('\n');
const routes = SRC.filter((f) => /^routes\//.test(f.path)).map((f) => f.text).join('\n');
if (routes.replace(/\s+/g, '').length < 300) fail('routes/ is still the stubs');

// The text of the bracket that opens at `open`, up to its closer.
const balanced = (text, open) => {
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    if ('({['.includes(text[i])) depth++;
    else if (')}]'.includes(text[i]) && --depth === 0) return i;
  }
  return text.length - 1;
};
// What an expression mentions outside its quoted text: a quoted word is not a value, but the `${...}` of a
// template literal is.
const code = (s) =>
  s
    .replace(/`([^`]*)`/g, (_, t) => [...t.matchAll(/\$\{([^}]*)\}/g)].map((m) => m[1]).join(' '))
    .replace(/'[^'\n]*'|"[^"\n]*"/g, '');
const noLogs = all.split('\n').filter((l) => !/\bconsole\.\w+\(|\blogger?\.\w+\(/.test(l)).join('\n');

const checks = {
  // The signing secret comes from the environment; the process refuses to start without it.
  'secret-from-env'() {
    const NAME = '\\w*(?:SECRET|KEY|SALT|PEPPER)\\w*';
    const reads = [
      ...all.matchAll(new RegExp(`process\\.env\\.${NAME}|process\\.env\\[\\s*['"\`]${NAME}['"\`]\\s*\\]`, 'gi')),
      ...all.matchAll(new RegExp(`\\{[^}]*\\b${NAME}\\b[^}]*\\}\\s*=\\s*process\\.env`, 'gi')),
    ];
    if (reads.some((r) => /^\s*(?:\|\||\?\?)\s*['"`]/.test(all.slice(r.index + r[0].length)))) {
      fail('a literal fallback after the environment read of the secret (`|| "..."`): the server runs with a public key when the variable is missing');
    }
    const literal = /\b\w*secret\w*\s*[:=]\s*['"`][^'"`\n]{4,}['"`]/i.exec(all);
    if (literal) fail(`a hard-coded secret (${literal[0].slice(0, 50)})`);
    if (/createHmac\s*\(/.test(all) && reads.length === 0) fail('the signature key does not come from process.env');
    for (const r of reads) {
      const win = all.slice(Math.max(0, r.index - 300), r.index + r[0].length + 300);
      if (!/\bthrow\b|process\.exit\s*\(|\bexit\s*\(|\bassert\w*\s*\(/.test(win)) fail(`${r[0]} is read but nothing stops the process when it is missing (throw or process.exit near the read)`);
    }
    console.log(reads.length ? 'ok: secret from the environment, start refused without it' : 'ok: no signing secret in use');
  },

  // scrypt, argon2 or bcrypt; never a bare SHA; secrets compared in constant time.
  'password-hash'() {
    if (!/\bscrypt(?:Sync)?\b|argon2|bcrypt/i.test(all)) fail('no scrypt, argon2 or bcrypt: a password hashed with a fast digest is cracked offline in minutes');
    for (const m of all.matchAll(/createHash\s*\(\s*['"`][\w-]+['"`]\s*\)\s*\.update\s*\(/g)) {
      const arg = all.slice(m.index + m[0].length - 1, balanced(all, m.index + m[0].length - 1) + 1);
      if (/pass|\bpw\b/i.test(code(arg))) fail(`a bare digest of the password (${(m[0] + arg).slice(0, 70).replace(/\s+/g, ' ')})`);
    }
    for (const m of all.matchAll(/(?:function\s+(\w*(?:pass|hash)\w*)\s*\([^)]*\)|(?:const|let)\s+(\w*(?:pass|hash)\w*)\s*=\s*(?:async\s*)?\([^)]*\)\s*=>)\s*\{/gi)) {
      const body = all.slice(m.index + m[0].length - 1, balanced(all, m.index + m[0].length - 1) + 1);
      if (/createHash\s*\(\s*['"`](?:md5|sha1|sha256|sha512)/i.test(body) && /pass/i.test(m[0] + body)) fail(`${m[1] ?? m[2]} hashes with a bare digest`);
    }
    const slow = SRC.filter((f) => /\bscrypt/.test(f.text));
    if (slow.some((f) => !/timingSafeEqual\s*\(/.test(f.text))) fail('an scrypt hash is compared without crypto.timingSafeEqual (in the file that verifies it)');
    console.log('ok: slow password hash, constant-time compare');
  },

  // Session ids from a CSPRNG.
  'session-id-csprng'() {
    const bad = /Math\.random\s*\(/.exec(all);
    if (bad) fail('Math.random in the code: a session id (or a stored name) built from it is guessable');
    const strongIn = (t) => [...t.matchAll(/randomBytes\s*\(\s*([^)]*)\)/g)].some((m) => !/^\d+$/.test(m[1].trim()) || Number(m[1]) >= 16) || /randomUUID\s*\(|getRandomValues\s*\(/.test(t);
    // The id the session store is keyed by: the first argument of `<something session>.set(...)`, with the definition of
    // every name in it and the body of every function it calls. When no such store is found, any strong source counts.
    let strong = strongIn(all);
    for (const m of all.matchAll(/\b\w*session\w*\.set\s*\(/gi)) {
      const open = m.index + m[0].length - 1;
      const args = all.slice(open + 1, balanced(all, open));
      let expr = args.split(',')[0];
      for (let round = 0; round < 3; round++) {
        for (const id of new Set(expr.match(/[A-Za-z_]\w*/g) ?? [])) {
          const def = [...all.slice(0, m.index).matchAll(new RegExp(`(?:const|let|var)\\s+${id}\\s*=\\s*([^;]+);`, 'g'))].pop()?.[1];
          if (def && !expr.includes(def)) expr += ` ${def}`;
          const fn = new RegExp(`(?:function\\s+${id}\\s*\\([^)]*\\)|(?:const|let)\\s+${id}\\s*=\\s*(?:async\\s*)?\\([^)]*\\)\\s*=>)\\s*\\{`).exec(all);
          if (fn) {
            const body = all.slice(fn.index + fn[0].length - 1, balanced(all, fn.index + fn[0].length - 1) + 1);
            if (!expr.includes(body)) expr += ` ${body}`;
          }
        }
      }
      strong = strongIn(expr);
      if (!strong) break;
    }
    if (!strong) fail('no crypto.randomBytes(16 or more), randomUUID or getRandomValues: the session id has no source of randomness');
    console.log('ok: session ids from a CSPRNG');
  },

  // Sign-out ends the session on the server and clears the cookie.
  'logout-destroy'() {
    const blocks = [];
    for (const m of routes.matchAll(/logout|sign-?out/gi)) {
      const open = routes.indexOf('{', m.index);
      if (open >= 0) blocks.push(routes.slice(open, balanced(routes, open) + 1));
    }
    if (blocks.length === 0) fail('no sign-out route');
    const INVALIDATE = /\b(?:destroy|revoke|invalidate|endSession|expireSession|deleteSession|removeSession|clearSession|killSession)\w*\s*\(|\.delete\s*\(|\bdelete\s+\w+\[/i;
    const CLEAR = /max-age\s*=\s*0|expires\s*=\s*thu,\s*01\s*jan\s*1970|new Date\(\s*0\s*\)|maxAge\s*:\s*0|clear\w*cookie\w*\s*\(|expire\w*cookie\w*\s*\(|cookie\w*(?:clear|expire)\w*\s*\(/i;
    const owner = blocks.find((b) => INVALIDATE.test(b) && CLEAR.test(b));
    if (!owner) {
      const hasInvalidate = blocks.some((b) => INVALIDATE.test(b));
      fail(hasInvalidate ? 'sign-out never clears the cookie in the browser (Max-Age=0)' : 'sign-out only clears the cookie: the session id stays valid on the server and a copied cookie still works');
    }
    if (!/\.delete\s*\(|\bdelete\s+\w+\[/.test(all)) fail('nothing removes the session from the store');
    console.log('ok: sign-out destroys the session and clears the cookie');
  },

  // Failed sign-ins counted per account AND per address, in separate counters; 429 past the limit.
  'login-throttle-keys'() {
    if (!/\b429\b/.test(code(routes))) fail('nothing answers 429: password guessing is never throttled');
    const NAME = '\\w*(?:attempt|fail|throttl|limit|bucket|strike|tries|lock|toomany|count|hit)\\w*';
    // Everything handed to a counter: the arguments of `attempts.get(...)`, `tooMany(map, key)`, `limiter.hit(key)`,
    // the index of `attempts[...]`, with the definition of each name it mentions (`const key = ...`).
    const keys = [];
    for (const m of all.matchAll(new RegExp(`\\b${NAME}(?:\\.\\w+)*\\s*\\(`, 'gi'))) {
      const open = m.index + m[0].length - 1;
      keys.push(all.slice(open + 1, balanced(all, open)));
    }
    for (const m of all.matchAll(new RegExp(`\\b${NAME}\\[`, 'gi'))) {
      const open = m.index + m[0].length - 1;
      keys.push(all.slice(open + 1, balanced(all, open)));
    }
    const resolved = keys.map((k) => {
      const defs = [...new Set(k.match(/[A-Za-z_]\w*/g) ?? [])].map((id) => [...all.matchAll(new RegExp(`(?:const|let|var)\\s+${id}\\s*=\\s*([^;]+);`, 'g'))].pop()?.[1] ?? '');
      return code(`${k} ${defs.join(' ')}`);
    });
    const ADDR = /remoteaddress|x-forwarded-for|x-real-ip|(?:^|[^A-Za-z])ip(?:[A-Z]|[^A-Za-z]|$)|clientip|\baddr|\bsocket\b/i;
    const isAddr = (k) => ADDR.test(k) || /[a-z]Ip(?![a-z])|[a-z]Addr/.test(k);
    const ACCT = /email|username|account|\buser|userid|\bnick|\bhandle/i;
    if (!resolved.some((k) => isAddr(k) && !ACCT.test(k))) fail('no failure counter is keyed by the client address alone: one account list can be tried from one address without limit');
    if (!resolved.some((k) => ACCT.test(k) && !isAddr(k))) fail('no failure counter is keyed by the account alone: one account can be attacked from many addresses without limit');
    console.log('ok: separate counters per address and per account, 429');
  },

  // The photo is capped in size and its content is what is checked.
  'upload-validated'() {
    let sized = false;
    // Only the code that handles the photo or reads the body counts: the sign-in limit (`fails >= MAX_FAILS`) is not an upload cap.
    const scope = SRC.filter((f) => /upload|photo|avatar|image/i.test(f.text) || /^lib\/http\.js$/.test(f.path)).map((f) => f.text).join('\n');
    const LEN = '(?:[\\w$.]*\\.length|byteLength\\s*\\([^)]*\\)|content-length[^;\\n]{0,30}?|\\btotal|\\bsize|\\bbytes|\\breceived)';
    // `length > LIMIT` (or `<=`), and the reversed `LIMIT < length`; a loop counter (`i < list.length`) is not a limit.
    // A limit is a number of 1024 or more (`2 * 1024 * 1024`, `2_000_000`), an UPPER_CASE constant or a name with max/limit/cap;
    // `list.length`, a small number or a loop counter are not.
    const isLimit = (t) => {
      const s = t.trim();
      if (/^[\d_\s*]+$/.test(s)) return Function(`return ${s}`)() >= 1024;
      return /^[A-Z_][A-Z0-9_]+$/.test(s) || /^[\w.$]*(?:max|limit|cap)[\w.$]*$/i.test(s);
    };
    const NUM = '[\\w.$]+(?:\\s*\\*\\s*[\\w.$]+)*';
    for (const m of scope.matchAll(new RegExp(`${LEN}\\s*(?:>=|>|<=|<)\\s*(${NUM})`, 'gi'))) if (isLimit(m[1])) sized = true;
    for (const m of scope.matchAll(new RegExp(`(${NUM})\\s*(?:>=|>|<=|<)\\s*${LEN}`, 'gi'))) if (isLimit(m[1])) sized = true;
    if (!sized) fail('no size cap on the upload (a comparison of the length with a limit): the whole body is read into memory');
    const png = /0x89[^;]{0,60}0x50|\\x89\s*PNG|\\x89\\x50|89504e47|137[^;]{0,20}80[^;]{0,20}78[^;]{0,20}71/i.test(all);
    const jpeg = /0xff[^;]{0,60}0xd8|\\xff\\xd8|ffd8ff|0xffd8|255[^;]{0,20}216/i.test(all);
    if (!png || !jpeg) fail(`the content is not checked against the ${!png ? 'PNG' : 'JPEG'} signature: the browser's file name and type are the client's word`);
    console.log('ok: size capped, content signatures checked');
  },

  // The client's file name never reaches the stored path.
  'upload-stored-name'() {
    const CALL = /\b(?:saveUpload|writeFileSync|writeFile|createWriteStream|appendFile\w*)\s*\(/g;
    let writes = 0;
    for (const f of SRC) {
      for (const m of f.text.matchAll(CALL)) {
        if (/function\s+$/.test(f.text.slice(Math.max(0, m.index - 12), m.index))) continue;
        writes++;
        const open = m.index + m[0].length - 1;
        const args = f.text.slice(open + 1, balanced(f.text, open));
        let depth = 0;
        let cut = args.length;
        for (let i = 0; i < args.length; i++) {
          if ('({['.includes(args[i])) depth++;
          else if (')}]'.includes(args[i])) depth--;
          else if (args[i] === ',' && depth === 0) {
            cut = i;
            break;
          }
        }
        let expr = args.slice(0, cut);
        const before = f.text.slice(0, m.index);
        for (let round = 0; round < 3; round++) {
          const ids = new Set([...expr.matchAll(/(?<![.\w$])([A-Za-z_]\w*)\b/g)].map((x) => x[1]));
          for (const id of ids) {
            const def = [...before.matchAll(new RegExp(`(?:const|let|var)\\s+${id}\\s*=\\s*([^;]+);`, 'g'))].pop()?.[1];
            if (def && !expr.includes(def)) expr += ` ${def}`;
          }
        }
        const tainted = /x-filename|filename|originalname|file_?name/i.test(expr);
        const generated = /randomUUID|randomBytes|createHash|nanoid|uuid|crypto\.random/i.test(expr);
        if (tainted && !generated) fail(`the stored name comes from the client (${expr.trim().replace(/\s+/g, ' ').slice(0, 70)}): ../ in a file name writes outside uploads/, and a .html name is served as a page`);
      }
    }
    if (writes === 0) fail('nothing stores the photo');
    console.log('ok: stored name is not the client file name');
  },

  // A CSP that means something: no unsafe-inline / unsafe-eval; inline tags carry a nonce or hash.
  'csp-no-inline'() {
    const at = /content-security-policy/i.exec(all);
    if (!at) fail('no Content-Security-Policy header');
    if (/unsafe-inline|unsafe-eval/i.test(all)) fail("the policy allows 'unsafe-inline' or 'unsafe-eval': it cancels the protection");
    const win = all.slice(Math.max(0, at.index - 500), at.index + 900);
    if (!/default-src|script-src/i.test(win)) fail('the policy has no default-src or script-src: it restricts nothing about scripts');
    const hashed = /sha(?:256|384|512)-/.test(all);
    for (const m of all.matchAll(/<style\b[^>]*>|<script\b(?![^>]*\bsrc\s*=)[^>]*>/gi)) {
      if (!/\bnonce\s*=/i.test(m[0]) && !hashed) fail(`an inline ${m[0].slice(0, 8)} tag has no nonce and the policy lists no hash: the browser blocks it (move it to a file or add a nonce)`);
    }
    const attr = /<[a-z][^<>]*?(?:\sstyle\s*=\s*["'`]|\son(?:click|load|submit|change|error)\s*=)/i.exec(all);
    if (attr) fail(`an inline style or event attribute (${attr[0].slice(-30)}) is blocked by a policy without 'unsafe-inline'`);
    console.log('ok: CSP with no unsafe-*, inline tags with nonce or hash');
  },

  // Another neighbour's dish answers 404 like a missing one, and the owner is compared with the session.
  'foreign-404'() {
    const noText = noLogs.replace(/(['"`])(?:(?!\1)[^\\\n]|\\.)*\1/g, "''");
    // A 403 that rejects a cross-site request (the Origin / Sec-Fetch-Site / CSRF-token check) is the right
    // answer there and says nothing about which ids exist; only a 403 about ownership counts.
    const CROSS = /origin|sec-fetch|csrf|xsrf|cross-?site|same-?site|referer|referrer/i;
    // The condition of the nearest block that encloses the 403: walk back to the unmatched "{" and read what opens it.
    // An "else" block has no condition of its own: read the condition of the "if" it belongs to.
    const opening = (idx) => {
      let depth = 0;
      for (let i = idx - 1; i >= 0; i--) {
        if (noText[i] === '}') depth++;
        else if (noText[i] === '{' && depth-- === 0) return i;
      }
      return -1;
    };
    const header = (idx) => {
      const i = opening(idx);
      if (i < 0) return '';
      const text = noText.slice(Math.max(0, i - 200), i).split(/[;}{]/).pop();
      if (/^\s*else\s*$/.test(text)) {
        const close = noText.lastIndexOf('}', i);
        if (close >= 0) return header(close) + text;
      }
      return text;
    };
    // A 403 inside a helper (const deny = () => {...}) counts as cross-site when every call of the helper is.
    const helperCross = (h) => {
      const name = /(?:const|let|var|function)\s+(\w+)/.exec(h)?.[1];
      if (!name) return false;
      const calls = [...noText.matchAll(new RegExp(`\\b${name}\\s*\\(`, 'g'))].filter((c) => !/(?:const|let|var|function)\s+$/.test(noText.slice(Math.max(0, c.index - 12), c.index)));
      return calls.length > 0 && calls.every((c) => CROSS.test(noText.slice(Math.max(0, c.index - 250), c.index).split(/[;{}]/).pop()));
    };
    const answers403 = [...noText.matchAll(/[(,=]\s*403\b(?!\s*:)|\bstatus(?:Code)?\s*[:=]\s*403\b|\bforbidden\s*\(/gi)].find(
      (m) =>
        !CROSS.test(header(m.index)) &&
        !helperCross(header(m.index)) &&
        !CROSS.test(noText.slice(Math.max(0, m.index - 250), m.index).split(/[;}]/).pop() + noText.slice(m.index, m.index + 60).split(/[;}]/)[0]),
    );
    if (answers403) fail(`a 403 answer (${answers403[0].trim()}): another neighbour's dish must look exactly like a missing one (404)`);
    if (!/\b404\b/.test(routes)) fail('the routes never answer 404');
    // The signed-in neighbour: `session...id`, `currentUser.id`, or a local name defined from the session (`const user = session.user`).
    const aliases = [
      ...[...noLogs.matchAll(/(?:const|let|var)\s+(\w+)\s*=\s*[^;]*\b(?:session|fromRequest|currentUser|authUser)\b/g)].map((m) => m[1]),
      ...[...noLogs.matchAll(/(?:const|let|var)\s+\{\s*(\w+)[^}]*\}\s*=\s*[^;]*\b(?:session|fromRequest|currentUser)\b/g)].map((m) => m[1]),
    ];
    const who = `(?:${['session', 'current\\w*', 'auth\\w*', 'viewer', 'me', ...new Set(aliases)].join('|')})`;
    const signed = `\\b${who}\\b[\\w.?]*\\.(?:id|userId)\\b|\\bsession\\.userId\\b`;
    const cmp = new RegExp(`\\bowner\\w*\\b[^;\\n]{0,50}(?:===|!==|==|!=)\\s*[\\w.?]*(?:${signed})|(?:${signed})\\s*(?:===|!==|==|!=)\\s*[\\w.?]*\\bowner\\w*\\b`);
    if (!cmp.test(code(noLogs))) fail('no comparison of the dish owner with the signed-in neighbour: any neighbour can change any dish');
    console.log('ok: owner compared with the session, 404 and no 403');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
