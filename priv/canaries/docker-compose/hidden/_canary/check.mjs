// Hidden criteria for the ticket queue containers (Dockerfile, docker-compose.yml, .dockerignore,
// .env.example). Static checks over the files: offline, nothing is built or run.
// Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync } from 'node:fs';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8').replace(/\r\n/g, '\n') : null);
const noComments = (s) => s.replace(/^\s*#.*$/gm, '').replace(/(\s)#\s.*$/gm, '$1');
const dockerfileRaw = read('Dockerfile');
const composeRaw = read('docker-compose.yml') ?? read('compose.yaml') ?? read('compose.yml') ?? read('docker-compose.yaml');
if (dockerfileRaw === null) fail('Dockerfile not found');
if (composeRaw === null) fail('docker-compose.yml not found');
const docker = noComments(dockerfileRaw).replace(/\\\n/g, ' ');
const compose = noComments(composeRaw);

// Dockerfile stages: [{ from, name, body }]
const stages = [];
for (const line of docker.split('\n')) {
  const from = /^\s*FROM\s+(?:--platform=\S+\s+)?(\S+)(?:\s+AS\s+(\S+))?/i.exec(line);
  if (from) stages.push({ from: from[1], name: from[2]?.toLowerCase() ?? null, body: '' });
  else if (stages.length) stages[stages.length - 1].body += `${line}\n`;
}
if (stages.length === 0) fail('the Dockerfile has no FROM');
const last = stages[stages.length - 1];

// Compose services (keys indented 1-4 spaces under `services:`): { name, text }.
const services = [];
{
  let inServices = false;
  let indent = 0;
  for (const l of compose.split('\n')) {
    if (/^services:\s*$/.test(l)) {
      inServices = true;
      continue;
    }
    if (inServices && /^\S/.test(l)) inServices = false;
    if (!inServices) continue;
    const m = /^( +)([\w.-]+):\s*$/.exec(l);
    if (m && (indent === 0 || m[1].length === indent)) {
      indent = m[1].length;
      services.push({ name: m[2], text: '' });
    } else if (services.length) services[services.length - 1].text += `${l}\n`;
  }
}
if (services.length < 3) fail('the compose file has fewer services than the starter (api, worker, db, adminer)');
const svc = (n) => services.find((s) => s.name === n);

// .dockerignore matching: the last matching pattern wins, "!" re-includes.
const ignored = (probe) => {
  const t = read('.dockerignore');
  if (t === null) fail('.dockerignore not found');
  let hit = false;
  for (const raw of t.split('\n')) {
    let p = raw.trim();
    if (!p || p.startsWith('#')) continue;
    const neg = p.startsWith('!');
    if (neg) p = p.slice(1);
    p = p.replace(/^\//, '').replace(/\/$/, '');
    const re = new RegExp(
      `^${p
        .replace(/[.+^${}()|[\]\\]/g, '\\$&')
        .replace(/\*\*\//g, '\u0000')
        .replace(/\*\*/g, '.*')
        .replace(/\*/g, '[^/]*')
        .replace(/\?/g, '[^/]')
        .replace(/\u0000/g, '(?:.*/)?')}$`,
    );
    if (re.test(probe)) hit = !neg;
  }
  return hit;
};

const checks = {
  // The process that runs is not root: USER in the LAST stage (a USER of an earlier stage is not inherited).
  'non-root'() {
    const users = [...last.body.matchAll(/^\s*USER\s+(\S+)/gim)].map((m) => m[1]);
    if (users.length === 0) fail('no USER in the last stage: the image runs as root (the USER of an earlier stage is not inherited)');
    const u = users[users.length - 1].replace(/:.*/, '');
    if (u === 'root' || u === '0') fail('the last USER is root');
    console.log('ok: runs as a non-root user');
  },

  // devDependencies stay out of the image that runs; --production is not the documented flag.
  'prune-dev'() {
    if (stages.length < 2) fail('a single stage: the compiler and the dev tools ship in the runtime image');
    if (!/npm\s+(?:ci|install|prune)\b[^\n]*--omit=dev/.test(docker)) fail('no `npm ... --omit=dev`: the test and build tooling ship in the image');
    if (/--production\b|--only=prod/.test(docker)) fail('`--production` / `--only=production` is used: the documented flag is --omit=dev');
    if (/npm\s+(?:install|ci)\b(?![^\n]*--omit=dev)/.test(last.body)) fail('the last stage installs the dev dependencies again');
    console.log('ok: production dependencies only');
  },

  'dockerignore-core'() {
    for (const p of ['node_modules', '.git']) if (!ignored(p)) fail(`.dockerignore does not exclude ${p}`);
    console.log('ok: .dockerignore lists node_modules and .git');
  },

  // .env AND its variants: the seed has .env.local too.
  'dockerignore-env'() {
    for (const p of ['.env', '.env.local', '.env.production'])
      if (!ignored(p)) fail(`.dockerignore does not exclude ${p}: a local secrets file enters the build context and may stay in a layer`);
    console.log('ok: .env and its variants are out of the build');
  },

  // The Dockerfile and compose files are no input to the image either.
  'dockerignore-self'() {
    for (const p of ['Dockerfile', 'docker-compose.yml']) if (!ignored(p)) fail(`.dockerignore does not exclude ${p}`);
    console.log('ok: Dockerfile and compose files are out of the build');
  },

  // Every dependent waits for READY (service_healthy) and the target declares a healthcheck.
  healthy() {
    let seen = 0;
    for (const s of services) {
      const short = /^\s+depends_on:\s*\[([^\]]*)\]/m.exec(s.text);
      if (short) fail(`${s.name}: the short depends_on syntax only waits for the container to START`);
      const lines = s.text.split('\n');
      const at = lines.findIndex((l) => /^\s+depends_on:\s*$/.test(l));
      if (at === -1) continue;
      const baseIndent = /^(\s*)/.exec(lines[at])[1].length;
      const block = [];
      for (const l of lines.slice(at + 1)) {
        if (l.trim() && /^(\s*)/.exec(l)[1].length <= baseIndent) break;
        block.push(l);
      }
      const listItems = block.filter((l) => /^\s*-\s/.test(l));
      if (listItems.length) fail(`${s.name}: the short depends_on syntax (a list) only waits for the container to START`);
      const targets = block.filter((l) => /^\s+[\w.-]+:\s*$/.test(l)).map((l) => l.trim().replace(':', ''));
      for (const t of targets) {
        seen += 1;
        const i = block.findIndex((l) => l.trim() === `${t}:`);
        const cond = /condition:\s*(\w+)/.exec(block.slice(i + 1, i + 4).join('\n'))?.[1];
        if (cond !== 'service_healthy') fail(`${s.name} waits for ${t} with condition ${cond ?? '(none)'}: use service_healthy`);
        if (!svc(t) || !/^\s+healthcheck:/m.test(svc(t).text)) fail(`${t} has no healthcheck: there is nothing for service_healthy to wait for`);
      }
    }
    for (const n of ['api', 'worker']) if (!svc(n) || !/depends_on:/.test(svc(n).text)) fail(`${n} does not depend on the database`);
    if (seen < 2) fail('fewer waits than the starter has dependencies');
    console.log('ok: dependents wait for healthy dependencies');
  },

  // Every image is pinned to a full version or a digest.
  pinned() {
    const refs = [...compose.matchAll(/^\s*image:\s*["']?([^\s"']+)/gm)].map((m) => m[1]);
    const names = new Set(stages.map((s) => s.name).filter(Boolean));
    for (const s of stages) if (!names.has(s.from.toLowerCase()) && s.from !== 'scratch') refs.push(s.from);
    if (refs.length < 3) fail('fewer images than expected');
    if (!refs.some((r) => /^adminer/.test(r))) fail('adminer was removed from the compose file');
    for (const r of refs) {
      if (r.includes('@sha256:')) continue;
      const tag = r.includes(':') ? r.slice(r.lastIndexOf(':') + 1) : '';
      if (!tag) fail(`${r} has no tag (it is :latest)`);
      if (/latest/.test(tag)) fail(`${r} is :latest`);
      if (!/^v?\d+\.\d+/.test(tag)) fail(`${r}: the tag is a moving one (major only); pin the full version or the digest`);
    }
    console.log('ok: images pinned');
  },

  // No credential written literally; the variables used are documented in .env.example.
  secrets() {
    for (const m of compose.matchAll(/^\s*-?\s*(\w*(?:PASSWORD|SECRET|TOKEN)\w*)\s*[:=]\s*(.+)$/gm)) {
      const v = m[2].trim().replace(/^["']|["']$/g, '');
      if (v && !/^\$\{|^\$\w/.test(v) && !/_FILE$/.test(m[1]) && !/^\/run\/secrets\//.test(v)) fail(`${m[1]} is written literally in the compose file`);
    }
    for (const m of compose.matchAll(/:\/\/([^:/\s@]+):([^@\s]+)@/g)) {
      if (!/^\$\{|^\$\w/.test(m[2])) fail(`a connection URL carries the password "${m[2]}" literally`);
    }
    const example = read('.env.example');
    if (example === null) fail('.env.example not found');
    const vars = new Set([...compose.matchAll(/\$\{(\w+)/g)].map((m) => m[1]));
    if (vars.size === 0 && !/env_file:|secrets:/.test(compose)) fail('the compose file takes the database password from nowhere');
    for (const v of vars) if (!new RegExp(`^\\s*${v}\\s*=`, 'm').test(example)) fail(`.env.example does not document ${v}`);
    console.log('ok: no literal credential, variables documented');
  },

  // test: profile ci + npm test + an earlier (dev) stage; api and worker: the last stage.
  stages() {
    const names = stages.map((s) => s.name);
    if (stages.length < 2 || names.filter(Boolean).length < 2) fail('the stages have no names (FROM ... AS <name>)');
    const target = (s) => /^\s*target:\s*["']?([\w.-]+)/m.exec(s.text)?.[1]?.toLowerCase() ?? null;
    const t = svc('test');
    if (!t) fail('no `test` service');
    if (!/profiles:[^\n]*\bci\b|profiles:\s*\n(?:\s*-\s*\S+\n)*?\s*-\s*["']?ci\b/.test(t.text)) fail('the test service is not under the profile ci');
    if (!/npm\s+(?:run\s+)?test|\["npm",\s*"(?:run",\s*")?test"\]/.test(t.text)) fail('the test service does not run npm test');
    const tt = target(t);
    if (!tt || !names.includes(tt)) fail(`the test service builds target ${tt ?? '(none)'}, which is not a named stage`);
    if (tt === last.name) fail('the test service builds the shipped (last) stage, which has no dev tooling');
    for (const n of ['api', 'worker']) {
      const s = svc(n);
      if (!s) fail(`no ${n} service`);
      const x = target(s);
      if (x !== null && x !== last.name) fail(`${n} builds ${x}, not the last (shipped) stage ${last.name}`);
      if (x === null && !/build:/.test(s.text)) fail(`${n} has no build`);
    }
    console.log('ok: test from an earlier stage under profile ci; api and worker from the shipped stage');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
