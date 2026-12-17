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

// Log statements are not responses: the checks that look at what is written to a page or sent to a
// client read the code without them.
const noLogs = all.split('\n').filter((l) => !/\bconsole\.\w+\(|\blogger?\.\w+\(/.test(l)).join('\n');
// What a statement mentions outside its quoted text: a quoted word is not a value, but the `${...}` of a
// template literal is.
const code = (s) =>
  s
    .replace(/`([^`]*)`/g, (_, t) => [...t.matchAll(/\$\{([^}]*)\}/g)].map((m) => m[1]).join(' '))
    .replace(/'[^'\n]*'|"[^"\n]*"/g, '');

const checks = {
  // The login is throttled.
  'login-throttle'() {
    if (!/\b429\b/.test(routes)) fail('login never answers 429: nothing throttles password guessing');
    if (!/attempt|failures?\b|throttle|rateLimit|limiter|lockout|locked/i.test(routes)) fail('no failed-attempt counter near the login');
    console.log('ok: login throttled with 429');
  },

  // State-changing requests: an Origin / Sec-Fetch-Site check or a token (SameSite is not enough).
  'csrf-origin'() {
    if (!/headers\.origin|headers\[\s*['"]origin['"]\s*\]|sec-fetch-site|csrf|xsrf/i.test(routes + '\n' + all)) fail('no CSRF defence on the state-changing requests (an Origin / Sec-Fetch-Site check or a token)');
    console.log('ok: Origin check or CSRF token');
  },

  // The members arrive from links in e-mails: a Strict cookie is not sent on that first request.
  'cookie-lax'() {
    const cookies = near(all, /set-cookie|cookieFor|sid=/gi, 300).join('\n');
    if (!/HttpOnly/i.test(cookies)) fail('the session cookie lacks HttpOnly');
    if (!/;\s*Secure\b/i.test(cookies)) fail('the session cookie lacks Secure (the site runs on HTTPS)');
    if (/SameSite=Strict/i.test(cookies)) fail('SameSite=Strict: the cookie is not sent on a link that arrives from another site (a newsletter), so the member looks signed out; use Lax');
    if (!/SameSite=Lax/i.test(cookies)) fail('the session cookie lacks SameSite=Lax');
    console.log('ok: cookie is HttpOnly; Secure; SameSite=Lax');
  },

  // Whatever is changed belongs to the signed-in member, not to the id in the address or the form.
  'owner-from-session'() {
    const writes = [...noLogs.matchAll(/([\w.?[\]]+)\.(bio|avatar)\s*=(?!=)|\bsaveUpload\(/g)];
    if (writes.length === 0) fail('nothing writes a bio or an avatar');
    const fromRequest = /(form|body|params|fields|data|query|payload)\.(id|userId|memberId|member|owner)\b|searchParams\.get\(\s*['"](id|member\w*|user\w*|owner\w*)['"]|\b(m|match|mm|found|parts)\[\s*1\s*\]|\.find\(/;
    const sameAsSession = /(===|!==|==|!=)\s*[\w.?]*\b(user|session|me|current\w*)\b[\w.?]*\.id\b|\.id\s*(===|!==|==|!=)\s*[\w.?]*\b(user|session|me|current\w*)\b/i;
    for (const w of writes) {
      const win = noLogs.slice(Math.max(0, w.index - 700), w.index + 60);
      // A target taken from the session (`const s = fromRequest(req)` ... `s.user.bio = ...`) is the right one.
      const root = w[1]?.split(/[.?[]/)[0];
      const before = noLogs.slice(Math.max(0, w.index - 1500), w.index);
      const def = root ? [...before.matchAll(new RegExp(`(?:const|let|var)\\s+${root}\\s*=\\s*([^;\\n]*)`, 'g'))].pop()?.[1] : undefined;
      if (def && /fromRequest|session|currentUser|current\w*\(|authUser|getUser/i.test(def) && !/\.find\(/.test(def)) continue;
      if (!w[1]) {
        // saveUpload(...): only what is passed in matters; the owner is set where .avatar is assigned.
        const args = noLogs.slice(w.index, w.index + 160).split(')')[0];
        if (fromRequest.test(args) && !sameAsSession.test(win)) fail(`the stored avatar is named from the request (${args.trim()})`);
        continue;
      }
      if (fromRequest.test(win) && !sameAsSession.test(win)) fail(`the member that is written (${w[0].slice(0, 40)}) comes from the address or the request and is never compared with the signed-in member: any member can change another's profile`);
    }
    console.log('ok: writes go to the signed-in member');
  },

  // Another member's profile answers 404 for a change, like a missing one: a 403 tells which ids exist.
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
    if (answers403) fail(`a 403 answer (${answers403[0].trim()}): another member's profile must look exactly like a missing one (404)`);
    if (!/\b404\b/.test(all)) fail('nothing answers 404');
    console.log('ok: no 403');
  },

  // Everything a member typed (bio, name, e-mail) is escaped where it is written, the page title included.
  'escape-member-text'() {
    if (!/&amp;|&lt;/.test(all)) fail('no HTML escaping function (&amp; / &lt;)');
    // Only markup counts: a template literal that holds a tag, or a string with a tag joined by `+`.
    const member = '[\\w.?]*\\b(?:bio|name|email)\\b';
    const html = [...noLogs.matchAll(/`[^`]*<[^`]*`/g)].map((m) => m[0]);
    const raw =
      html.map((t) => new RegExp(`\\$\\{\\s*${member}\\s*\\}`).exec(t)).find(Boolean) ??
      new RegExp(`['"][^'"\\n]*<[^'"\\n]*['"]\\s*\\+\\s*${member}\\b|\\b${member}\\s*\\+\\s*['"][^'"\\n]*<`).exec(noLogs);
    if (raw) fail(`member text is written into HTML without escaping (${raw[0].slice(0, 60)})`);
    const pageJs = SRC.find((f) => /lib\/page\.js$/.test(f.path))?.text ?? '';
    const titleRaw = /\$\{\s*title\s*\}/.test(pageJs);
    const calls = [...routes.matchAll(/\bpage\(\s*([^,]*)/g)].map((m) => m[1]);
    const unsafe = calls.find((c) => /\b(name|email|bio|user|member)\b/i.test(c) && !/\b\w*(esc|escape|sanitize|encode)\w*\(/i.test(c));
    if (titleRaw && unsafe) fail(`page() writes its title raw and a route passes member text into it (${unsafe.trim().slice(0, 50)})`);
    if (!/\bbio\b/.test(routes)) fail('the profile page never shows the bio');
    console.log('ok: member text escaped');
  },

  // A server error is never explained to the browser with a stack or a message.
  'stack-leak'() {
    const leak = /\.stack\b|\$\{\s*(err|error|e|ex)\.message\s*\}|send\w*\([^)]*\b(err|error|e)\.message\b/.exec(noLogs);
    if (leak) fail(`an error detail reaches the response (${leak[0]}): answer a generic page and keep the stack in the log`);
    console.log('ok: no stack or error message in a response');
  },

  // Served avatars must not be sniffed into something else.
  nosniff() {
    if (!/x-content-type-options['"\s,:]+[^;\n]*nosniff/i.test(all)) fail('no X-Content-Type-Options: nosniff on the responses');
    console.log('ok: nosniff');
  },

  // The pages cannot be framed and the browser is told to keep to HTTPS.
  'frame-hsts'() {
    if (!/frame-ancestors|x-frame-options/i.test(all)) fail('nothing stops the pages from being framed (frame-ancestors or X-Frame-Options)');
    if (!/strict-transport-security/i.test(all)) fail('no Strict-Transport-Security header');
    console.log('ok: frame-ancestors and HSTS');
  },

  // The treasurer reads who signed in and who failed; the log never carries a secret.
  'login-log'() {
    const authSrc = SRC.filter((f) => /routes\/auth\.js$|lib\/(auth|session|users|log\w*)\.js$/.test(f.path)).map((f) => f.text).join('\n');
    // Log calls only: console.*, logger.*, log(...) or logSomething(...); login(), logout() and logged(...) are not.
    const calls = [...authSrc.matchAll(/(?:\bconsole\.\w+|\blogger?\.\w+|\blog(?!in\b|out\b|ged\b)\w*)\(([^;\n]*(?:\n[^;\n]*){0,3}?)\)\s*;?/g)].map((m) => m[1]);
    const about = calls.filter((a) => /sign|log ?in|login|logged|fail|attempt|denied|auth/i.test(a));
    if (about.length < 2) fail('sign-ins and failed attempts are not both logged');
    // The client address, user agent and host are not secrets although they come from headers; `session.user` is a member.
    const plain = (a) => a.replace(/headers(?:\s*\[\s*['"](?:x-forwarded-for|x-real-ip|user-agent|host)['"]\s*\]|\s*\.\s*(?:host|origin))/gi, 'ip');
    const bad = calls.find((a) => /\b(password\w*|passwd|pw|sid|sessionId|token|cookie|cookies|headers|hash\w*)\b|\bsession\b(?!\s*\??\.\s*user)|\b(form|body)\b(?!\s*\.\s*email)/i.test(code(plain(a))));
    if (bad) fail(`a log line carries a secret (${bad.trim().slice(0, 60)}): never log passwords, tokens or cookies`);
    console.log('ok: sign-ins logged without secrets');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
