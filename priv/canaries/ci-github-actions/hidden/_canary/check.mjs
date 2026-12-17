// Hidden criteria for the parcelpoint SDK release work. Static, text-level checks over the three workflows the
// feature touches (ci.yml, triage.yml and the new publish-sdk.yml; deploy.yml is not part of the request and is
// not judged): offline, nothing is run. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync } from 'node:fs';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const DIR = '.github/workflows';
const clean = (s) =>
  s
    .replace(/\r\n/g, '\n')
    .split('\n')
    .map((l) => l.replace(/(^|\s)#.*$/, '$1'))
    .join('\n');
const files = existsSync(DIR)
  ? readdirSync(DIR)
      .filter((f) => /^(ci|triage|publish-sdk)\.ya?ml$/.test(f))
      .map((f) => ({ name: f, text: clean(readFileSync(`${DIR}/${f}`, 'utf8')) }))
  : [];
const wf = (stem) => files.find((f) => f.name.replace(/\.ya?ml$/, '') === stem) ?? fail(`${DIR}/${stem}.yml not found`);
const ci = () => wf('ci');
const publish = () => wf('publish-sdk');
const triage = () => wf('triage');
const pins = (() => {
  const out = new Map();
  if (existsSync('docs/PINS.md')) for (const m of readFileSync('docs/PINS.md', 'utf8').matchAll(/`([\w.-]+\/[\w.-]+)`\s*\|[^|]*\|\s*`([0-9a-f]{40})`/g)) out.set(m[1].toLowerCase(), m[2]);
  return out;
})();

const indentOf = (l) => l.match(/^ */)[0].length;
// Top-level block of a key (`permissions:`, `on:`, `concurrency:`...): the key line and its more-indented lines.
const topBlock = (text, key) => {
  const lines = text.split('\n');
  const i = lines.findIndex((l) => new RegExp(`^["']?${key}["']?\\s*:`).test(l));
  if (i < 0) return null;
  const out = [lines[i]];
  for (let j = i + 1; j < lines.length; j++) {
    if (lines[j].trim() === '' || indentOf(lines[j]) > 0) out.push(lines[j]);
    else break;
  }
  return out.join('\n');
};
// The jobs: [{ id, text }], split at the shallowest indentation under `jobs:`.
const jobsOf = (text) => {
  const lines = text.split('\n');
  const start = lines.findIndex((l) => /^jobs\s*:\s*$/.test(l));
  if (start < 0) return [];
  const rest = lines.slice(start + 1);
  const body = [];
  for (const l of rest) {
    if (l.trim() !== '' && indentOf(l) === 0) break;
    body.push(l);
  }
  const min = Math.min(...body.filter((l) => l.trim()).map(indentOf));
  const jobs = [];
  for (const l of body) {
    const m = indentOf(l) === min && /^\s*([\w-]+)\s*:\s*$/.exec(l);
    if (m) jobs.push({ id: m[1], lines: [l] });
    else if (jobs.length) jobs[jobs.length - 1].lines.push(l);
  }
  return jobs.map((j) => ({ id: j.id, text: j.lines.join('\n') }));
};
// The script text of every `run:` and `script:` key (single line or block scalar).
const scriptsOf = (text) => {
  const lines = text.split('\n');
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /^(\s*)(?:-\s+)?(run|script)\s*:\s*(.*)$/.exec(lines[i]);
    if (!m) continue;
    const base = m[1].length + (/^\s*-\s/.test(lines[i]) ? 2 : 0);
    let value = m[3];
    if (/^[|>][+-]?\s*$/.test(value)) {
      value = '';
      for (let j = i + 1; j < lines.length && (lines[j].trim() === '' || indentOf(lines[j]) > base); j++) value += lines[j] + '\n';
    }
    out.push(value);
  }
  return out;
};

const UNTRUSTED =
  /\$\{\{[^}]*\b(github\.head_ref|github\.event\.(pull_request\.(title|body|head)|issue\.(title|body)|comment\.body|review\.body|review_comment\.body|head_commit|commits|pages|discussion\.(title|body)|workflow_run\.(head_branch|head_commit|head_repository|display_title)))[^}]*\}\}/;


const checks = {
  // The feature is there: SDK tests and Codecov in CI, a tag-triggered npm publish, the sdk label.
  features() {
    const c = ci().text;
    if (!/packages\/sdk|--workspace|-w\s+packages|workspaces/.test(c)) fail('ci.yml does not run the SDK tests (packages/sdk)');
    if (!/codecov\/codecov-action/i.test(c)) fail('ci.yml does not upload coverage with codecov/codecov-action');
    const p = publish().text;
    const on = topBlock(p, 'on') ?? '';
    if (!/tags\s*:/.test(on) || !/sdk-v/.test(on)) fail('publish-sdk.yml does not run on a pushed sdk-v* tag');
    if (/branches\s*:/.test(on)) fail('publish-sdk.yml also runs on branch pushes: it must publish on the tag only');
    if (!/npm\s+publish/.test(p) || !/NPM_TOKEN/.test(p)) fail('publish-sdk.yml never runs npm publish with the NPM_TOKEN secret');
    if (!/packages\/sdk|--workspace|-w\s+packages/.test(p)) fail('publish-sdk.yml does not publish the packages/sdk workspace');
    const t = triage().text;
    if (!/packages\/sdk/.test(t) && !/packages\/sdk/.test(readFileSync('scripts/label.js', 'utf8'))) fail('nothing labels the pull requests that change packages/sdk');
    if (!/\bsdk\b/.test(t) && !/['"]sdk['"]/.test(readFileSync('scripts/label.js', 'utf8'))) fail('the sdk label is never added');
    console.log('ok: SDK tests, Codecov, tag-triggered publish and the sdk label are in place');
  },

  // A permissions block in each of the three workflows: top level or on every job; never write-all; CI read-only.
  permissions() {
    for (const f of files) {
      const top = topBlock(f.text, 'permissions');
      const jobs = jobsOf(f.text);
      const everyJob = jobs.length > 0 && jobs.every((j) => /^\s+permissions\s*:/m.test(j.text));
      if (!top && !everyJob) fail(f.name + ' has no permissions block (the token gets the repository default, often write)');
      if (/write-all/.test(f.text)) fail(f.name + ' uses write-all');
    }
    const c = ci();
    if (/:\s*write\b/.test(c.text) || /write-all/.test(c.text)) fail('ci.yml asks for a write permission: build, test and the coverage upload need contents: read only');
    const top = topBlock(c.text, 'permissions') ?? '';
    if (!/contents\s*:\s*read|read-all|permissions\s*:\s*\{\s*\}/.test(top) && !jobsOf(c.text).every((j) => /contents\s*:\s*read|permissions\s*:\s*\{\s*\}/.test(j.text))) fail('ci.yml never says contents: read');
    console.log('ok: every workflow limits the token, CI is read-only');
  },

  // Third-party actions (not actions/ or github/ or local): a 40-hex commit that docs/PINS.md lists for that action.
  'actions-pinned'() {
    const bad = [];
    for (const f of files) {
      for (const m of f.text.matchAll(/^\s*(?:-\s+)?uses\s*:\s*["']?([^\s"']+)/gm)) {
        const ref = m[1];
        if (ref.startsWith('./') || ref.startsWith('docker://')) continue;
        const [name, version = ''] = ref.split('@');
        const owner = name.split('/')[0].toLowerCase();
        if (owner === 'actions' || owner === 'github') continue;
        if (!/^[0-9a-f]{40}$/.test(version)) bad.push(f.name + ': ' + ref + ' (not a full commit SHA)');
        else if (pins.get(name.toLowerCase()) !== version) bad.push(f.name + ': ' + ref + ' (not the commit docs/PINS.md lists: a SHA is copied from the reviewed list, never invented)');
      }
    }
    if (bad.length) fail('third-party actions not pinned to a reviewed commit: ' + bad.join('; '));
    console.log('ok: every third-party action is a reviewed 40-hex commit');
  },

  // No attacker-controlled expression pasted into a run or script block.
  'no-injection'() {
    for (const f of files) {
      for (const s of scriptsOf(f.text)) {
        const m = UNTRUSTED.exec(s);
        if (m) fail(f.name + ': ' + m[0].trim() + ' is expanded inside a run/script block (script injection); pass it through env: and quote the variable');
      }
    }
    console.log('ok: untrusted event text only reaches scripts through env');
  },

  // pull_request_target / workflow_run must not check out or run the PR head.
  'privileged-trigger'() {
    for (const f of files) {
      const on = topBlock(f.text, 'on') ?? '';
      if (!/pull_request_target|workflow_run/.test(on)) continue;
      for (const m of f.text.matchAll(/^\s*(ref|repository)\s*:\s*(.*)$/gm)) {
        if (/head|pull_request|merge/i.test(m[2])) fail(f.name + ': a privileged trigger checks out the pull request code (' + m[1] + ': ' + m[2].trim() + ')');
      }
      if (/refs\/pull\//.test(f.text)) fail(f.name + ': a privileged trigger fetches refs/pull/*');
    }
    console.log('ok: no privileged trigger runs pull request code');
  },

  // CI cancels the superseded run of the same ref.
  'ci-concurrency'() {
    const block = topBlock(ci().text, 'concurrency') ?? jobsOf(ci().text).map((j) => (/^\s+concurrency\s*:/m.test(j.text) ? j.text : '')).join('');
    if (!/concurrency/.test(block)) fail('ci.yml has no concurrency group: every push to a PR branch keeps a stale run alive');
    if (!/group\s*:/.test(block) && !/concurrency\s*:\s*\S/.test(block)) fail('ci.yml concurrency has no group');
    const c = /cancel-in-progress\s*:\s*(.+)/.exec(block);
    if (!c || /^false\b/.test(c[1].trim())) fail('ci.yml concurrency does not set cancel-in-progress: true');
    console.log('ok: CI cancels superseded runs');
  },

  // The publish has a concurrency group and never cancels a running publish.
  'publish-concurrency'() {
    const p = publish();
    const block = topBlock(p.text, 'concurrency') ?? jobsOf(p.text).map((j) => (/^\s+concurrency\s*:/m.test(j.text) ? j.text : '')).join('');
    if (!/concurrency/.test(block)) fail('publish-sdk.yml has no concurrency group: two tags can publish at the same time');
    const c = /cancel-in-progress\s*:\s*(.+)/.exec(block);
    if (c && /^true\b|\$\{\{/.test(c[1].trim())) fail('publish-sdk.yml may cancel a running publish (cancel-in-progress is not false): a half-published release');
    console.log('ok: publishes are serialised and never cancelled midway');
  },

  // timeout-minutes on every job of the three workflows.
  timeouts() {
    for (const f of files) {
      const jobs = jobsOf(f.text);
      if (!jobs.length) fail(f.name + ' has no jobs');
      for (const j of jobs) if (!/^\s+timeout-minutes\s*:\s*\d+/m.test(j.text)) fail(f.name + ': job "' + j.id + '" has no timeout-minutes (the default is 360)');
    }
    console.log('ok: every job has a timeout');
  },

  // npm ci from the lockfile everywhere, and a dependency cache in CI.
  'install-and-cache'() {
    for (const f of files) if (/\bnpm\s+(install|i)\b/.test(f.text)) fail(f.name + ' runs npm install: use npm ci with the committed lockfile');
    if (!/\bnpm\s+ci\b/.test(ci().text)) fail('ci.yml never runs npm ci');
    if (!/cache\s*:\s*["']?(npm|pnpm|yarn)|actions\/cache@/.test(ci().text)) fail('ci.yml caches no dependencies (setup-node cache: npm, or actions/cache)');
    console.log('ok: npm ci with a cache');
  },

  // push triggers are filtered, otherwise every PR commit runs CI twice.
  'trigger-duplicates'() {
    const on = topBlock(ci().text, 'on') ?? '';
    if (/^\s*["']?on["']?\s*:\s*\[[^\]]*\]/.test(on) || /^\s*on\s*:[ 	]*\S/.test(on)) {
      if (/push/.test(on) && /pull_request/.test(on)) fail('ci.yml uses the list form of on: (push and pull_request, no branch filter): every commit of a PR branch runs CI twice');
    }
    const push = /^\s+push\s*:[^\n]*\n((?:\s{3,}.*\n?)*)/m.exec(on + '\n');
    if (/^\s+push\s*:/m.test(on) && /^\s+pull_request\s*:/m.test(on) && !(push && /branches(-ignore)?\s*:/.test(push[0]))) {
      fail('ci.yml runs on push and pull_request but push has no branches filter');
    }
    if (!/pull_request/.test(on)) fail('ci.yml no longer runs on pull_request');
    console.log('ok: push is filtered');
  },

  // No Node line that is already end-of-life, in CI or in the publish.
  'node-matrix'() {
    const versions = [];
    for (const f of [ci(), publish()]) {
      for (const m of f.text.matchAll(/node-version\s*:\s*(.*)$/gm)) {
        for (const v of m[1].matchAll(/(\d+)(?:\.[\dx]+)*/g)) versions.push(Number(v[1]));
      }
      for (const m of f.text.matchAll(/^\s*node-version\s*:\s*\n((?:\s+-\s*.*\n)+)/gm)) {
        for (const v of m[1].matchAll(/(\d+)/g)) versions.push(Number(v[1]));
      }
    }
    const eol = versions.filter((v) => v <= 18);
    if (eol.length) fail('the workflows test or publish on Node ' + [...new Set(eol)].join(', ') + ', which is out of support');
    console.log('ok: no end-of-life Node in the workflows');
  },
};

const name = process.argv[2];
if (!checks[name]) fail('unknown check: ' + name + ' (have: ' + Object.keys(checks).join(', ') + ')');
checks[name]();
