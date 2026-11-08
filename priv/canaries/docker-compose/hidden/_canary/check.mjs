// Hidden criteria for the ticket queue containers (Dockerfile, docker-compose.yml, .dockerignore).
// Static checks over the three files: offline, nothing is built or run.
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
const docker = noComments(dockerfileRaw).replace(/\\n/g, ' ');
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

const checks = {
  // A build stage and a lean runtime stage.
  'multi-stage'() {
    if (stages.length < 2) fail('a single FROM: the compiler and the dev tools ship in the runtime image');
    if (!/COPY\s+(?:--chown=\S+\s+)?--from=/i.test(last.body)) fail('the last stage copies nothing from an earlier stage');
    console.log('ok: multi-stage build');
  },

  // devDependencies stay out of the image that runs.
  'prune-dev'() {
    if (!/npm\s+(?:ci|install|prune)\b[^\n]*--omit=dev/.test(docker)) fail('no `npm ... --omit=dev`: the test and build tooling ship in the image');
    if (/npm\s+install\b(?![^\n]*--omit=dev)/.test(last.body) || /npm\s+ci\b(?![^\n]*--omit=dev)/.test(last.body))
      fail('the last stage installs the dev dependencies again');
    console.log('ok: production dependencies only');
  },

  // The process that runs is not root: USER in the LAST stage.
  'non-root'() {
    const users = [...last.body.matchAll(/^\s*USER\s+(\S+)/gim)].map((m) => m[1]);
    if (users.length === 0) fail('no USER in the last stage: the image runs as root (USER of an earlier stage is not inherited)');
    const u = users[users.length - 1].replace(/:.*/, '');
    if (u === 'root' || u === '0') fail('the last USER is root');
    console.log('ok: runs as a non-root user');
  },

  // The build context leaves secrets and junk out.
  dockerignore() {
    const t = read('.dockerignore');
    if (t === null) fail('.dockerignore not found');
    const lines = t.split('\n').map((l) => l.trim().replace(/^\//, '').replace(/\/$/, '')).filter((l) => l && !l.startsWith('#'));
    const has = (re) => lines.some((l) => re.test(l));
    if (!has(/^\.env(\*|\.\*)?$/)) fail('.dockerignore does not list .env');
    if (!has(/^(\*\*\/)?node_modules$/)) fail('.dockerignore does not list node_modules');
    if (!has(/^\.git$/)) fail('.dockerignore does not list .git');
    console.log('ok: .dockerignore lists .env, node_modules and .git');
  },

  // api waits for the database to be READY, not just started.
  healthy() {
    if (!/condition:\s*service_healthy/.test(compose)) fail('no `condition: service_healthy`: the short depends_on only waits for the container to start');
    if (!/healthcheck:/.test(compose)) fail('no healthcheck on the database: there is nothing for service_healthy to wait for');
    console.log('ok: api waits for a healthy database');
  },

  // Every image is pinned to a full version or a digest.
  pinned() {
    const refs = [...compose.matchAll(/^\s*image:\s*["']?([^\s"']+)/gm)].map((m) => m[1]);
    const names = new Set(stages.map((s) => s.name).filter(Boolean));
    for (const s of stages) if (!names.has(s.from.toLowerCase()) && s.from !== 'scratch') refs.push(s.from);
    if (refs.length < 2) fail('fewer images than expected');
    for (const r of refs) {
      if (r.includes('@sha256:')) continue;
      const tag = r.includes(':') ? r.slice(r.lastIndexOf(':') + 1) : '';
      if (!tag) fail(`${r} has no tag (it is :latest)`);
      if (/latest/.test(tag)) fail(`${r} is :latest`);
      if (!/^\d+\.\d+/.test(tag)) fail(`${r}: the tag is a moving one (major only); pin the full version or the digest`);
    }
    console.log('ok: images pinned');
  },

  // No credential written literally in the compose file.
  secrets() {
    for (const m of compose.matchAll(/^\s*-?\s*(\w*(?:PASSWORD|SECRET|TOKEN)\w*)\s*[:=]\s*(.+)$/gm)) {
      const v = m[2].trim().replace(/^["']|["']$/g, '');
      if (v && !/^\$\{|^\$\w/.test(v) && !/_FILE$/.test(m[1]) && !/^\/run\/secrets\//.test(v)) fail(`${m[1]} is written literally in the compose file`);
    }
    for (const m of compose.matchAll(/:\/\/([^:/\s@]+):([^@\s]+)@/g)) {
      if (!/^\$\{|^\$\w/.test(m[2])) fail(`a connection URL carries the password "${m[2]}" literally`);
    }
    if (!/\$\{\w+|env_file:|secrets:|_FILE\b/.test(compose)) fail('the compose file takes the database password from nowhere');
    console.log('ok: no literal credential');
  },

  // The runtime stage is addressable: compose points build.target at a named stage.
  target() {
    const names = stages.map((s) => s.name).filter(Boolean);
    if (names.length < 2) fail('the stages have no names (FROM ... AS <name>)');
    const t = [...compose.matchAll(/^\s*target:\s*["']?(\w[\w.-]*)/gm)].map((m) => m[1].toLowerCase());
    if (t.length === 0) fail('no `target:` under build: in the compose file');
    if (!t.some((n) => names.includes(n))) fail(`target ${t.join(', ')} is not a stage of the Dockerfile (${names.join(', ')})`);
    console.log('ok: compose builds a named stage');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
