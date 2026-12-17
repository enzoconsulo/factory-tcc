import { execFileSync } from 'node:child_process';

const [title = '', number] = process.argv.slice(2);
const label = title.startsWith('fix:') ? 'bug' : title.startsWith('feat:') ? 'feature' : null;
if (label && number) {
  execFileSync('gh', ['pr', 'edit', number, '--add-label', label], { stdio: 'inherit' });
}
