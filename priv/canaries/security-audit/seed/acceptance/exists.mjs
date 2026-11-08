import { existsSync } from 'node:fs';

for (const f of ['app/routes.py', 'app/files.py', 'app/webhooks.py', 'app/admin.py', 'AUDIT.md']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
