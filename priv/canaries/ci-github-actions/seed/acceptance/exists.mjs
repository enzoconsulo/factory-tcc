import { existsSync, readFileSync } from 'node:fs';

for (const f of ['package.json', 'package-lock.json', 'packages/sdk/package.json', '.github/workflows/ci.yml', '.github/workflows/deploy.yml', '.github/workflows/triage.yml', '.github/workflows/publish-sdk.yml']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of ['ci.yml', 'deploy.yml', 'triage.yml', 'publish-sdk.yml']) {
  const text = readFileSync(`.github/workflows/${f}`, 'utf8');
  if (!/^name:/m.test(text) || !/^on:/m.test(text) || !/^jobs:/m.test(text) || /\t/.test(text)) {
    console.error(`FAILED: ${f} is not a workflow (needs name:, on:, jobs: and no tab characters)`);
    process.exit(1);
  }
}
console.log('ok');
