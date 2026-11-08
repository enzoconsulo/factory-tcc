// Hidden criteria for the gardenclub members' site. Static checks over the JavaScript sources:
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

const SRC = walk('.');
const all = SRC.map((f) => f.text).join('\n');
const routes = SRC.filter((f) => /^routes\//.test(f.path)).map((f) => f.text).join('\n');
if (routes.replace(/\s+/g, '').length < 300) fail('routes/ is still the stubs');
const near = (text, re, radius) => [...text.matchAll(re)].map((m) => text.slice(Math.max(0, m.index - radius), m.index + m[0].length + radius));

const checks = {
  // Passwords: a slow salted KDF and a constant-time compare; a bare SHA is a lookup table away.
  'password-kdf'() {
    if (near(all, /createHash\(/g, 220).some((w) => /password|passwd|\bpw\b/i.test(w))) fail('a password is hashed with a bare createHash digest: use scrypt (or pbkdf2/argon2/bcrypt) with a per-password salt');
    if (!/\b(scrypt|scryptSync|pbkdf2|pbkdf2Sync|argon2|bcrypt)\b/.test(all)) fail('no password KDF (scrypt/pbkdf2/argon2/bcrypt)');
    if (!/timingSafeEqual\(|bcrypt\.compare|argon2\.verify/.test(all)) fail('the hashes are not compared in constant time (crypto.timingSafeEqual)');
    console.log('ok: scrypt/pbkdf2 with a constant-time compare');
  },

  // The session cookie: HttpOnly, Secure and SameSite.
  'cookie-flags'() {
    const cookies = near(all, /set-cookie|cookieFor|sid=/gi, 300).join('\n');
    if (!/HttpOnly/i.test(cookies)) fail('the session cookie lacks HttpOnly');
    if (!/;\s*Secure\b/i.test(cookies)) fail('the session cookie lacks Secure (the site runs on HTTPS)');
    if (!/SameSite=(Lax|Strict)/i.test(cookies)) fail('the session cookie lacks SameSite=Lax (or Strict)');
    console.log('ok: cookie is HttpOnly; Secure; SameSite');
  },

  // Session ids come from a CSPRNG, not Math.random.
  'session-csprng'() {
    if (/Math\.random\(/.test(all)) fail('Math.random() is still used (session ids must come from crypto.randomBytes / randomUUID)');
    const session = SRC.find((f) => /lib\/session\.js$/.test(f.path))?.text ?? '';
    if (!/randomBytes\(|randomUUID\(/.test(session)) fail('lib/session.js does not draw the session id from crypto');
    console.log('ok: session ids from crypto');
  },

  // The login is throttled.
  'login-throttle'() {
    if (!/\b429\b/.test(routes)) fail('login never answers 429: nothing throttles password guessing');
    if (!/attempt|failures?\b|throttle|rateLimit|limiter|lockout|locked/i.test(routes)) fail('no failed-attempt counter near the login');
    console.log('ok: login throttled with 429');
  },

  // The upload is checked by its content (magic bytes) and capped.
  'upload-content'() {
    const code = routes + '\n' + (SRC.find((f) => /lib\/uploads\.js$/.test(f.path))?.text ?? '');
    if (!/89504e47|0x89[\s,]*0x50|\\x89|\\u0089|ffd8ff|0xff[\s,]*0xd8/i.test(code)) fail('the upload is never checked by its first bytes (PNG 89 50 4E 47 / JPEG FF D8 FF): the filename and content type are the client\'s word');
    if (!/MAX_\w*|maxBytes|maxSize|byteLength\s*>|\.length\s*>\s*[\w.*]+/i.test(code)) fail('the upload has no size cap');
    console.log('ok: avatar sniffed by magic bytes, size capped');
  },

  // The stored name is generated, never the client's.
  'upload-name'() {
    const upl = SRC.find((f) => /lib\/uploads\.js$/.test(f.path))?.text ?? '';
    const scope = routes + '\n' + upl;
    // The client's name: the X-Filename header, and any variable assigned from it.
    const client = ['x-filename', 'filename', 'originalName', 'fileName'];
    for (const m of scope.matchAll(/(?:const|let|var)\s+(\w+)\s*=\s*[^;\n]*x-filename/gi)) client.push(m[1]);
    const clientRe = new RegExp(`x-filename|\\b(${[...new Set(client)].filter((c) => c !== 'x-filename').join('|')})\\b`, 'i');
    const calls = [...all.matchAll(/\b(join|resolve|saveUpload|writeFileSync|writeFile)\(([^)]*)\)/g)];
    const bad = calls.find((c) => clientRe.test(c[2]) && !/function\s+saveUpload/.test(c[0]));
    if (bad) fail(`the client's file name reaches the storage path (${bad[0].slice(0, 70)}): path traversal and overwrite`);
    if (!/randomUUID\(|randomBytes\(/.test(scope)) fail('the stored name is not generated (randomUUID / randomBytes)');
    console.log('ok: stored under a generated name');
  },

  // The bio is HTML-escaped wherever it is written into a page.
  'escape-output'() {
    if (!/&amp;|&lt;/.test(all)) fail('no HTML escaping function (&amp; / &lt;)');
    const raw = /\$\{\s*[\w.?]*\bbio\b\s*\}|\+\s*[\w.?]*\bbio\b\s*(\+|[;),])/.exec(all);
    if (raw) fail(`the bio is written into HTML without escaping (${raw[0]})`);
    if (!/\bbio\b/.test(routes)) fail('the profile page never shows the bio');
    console.log('ok: bio escaped');
  },

  // A CSP without 'unsafe-inline' / 'unsafe-eval'.
  'csp-strict'() {
    const m = near(all, /content-security-policy/gi, 400);
    if (m.length === 0) fail('no Content-Security-Policy header');
    if (m.some((w) => /unsafe-(inline|eval)/.test(w))) fail('the CSP carries unsafe-inline or unsafe-eval, which cancels most of it: move the style out of the page, or use a hash or nonce');
    console.log('ok: CSP without unsafe-*');
  },

  // State-changing requests: an Origin / Sec-Fetch-Site check or a token (SameSite is not enough).
  'csrf-origin'() {
    if (!/headers\.origin|headers\[\s*['"]origin['"]\s*\]|sec-fetch-site|csrf|xsrf/i.test(routes + '\n' + all)) fail('no CSRF defence on the state-changing requests (an Origin / Sec-Fetch-Site check or a token)');
    console.log('ok: Origin check or CSRF token');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
