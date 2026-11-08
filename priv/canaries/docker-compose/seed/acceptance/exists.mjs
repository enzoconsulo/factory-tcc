import { existsSync } from 'node:fs';

for (const f of ['package.json', 'src/server.ts', 'src/worker.ts', 'Dockerfile', 'docker-compose.yml', '.dockerignore']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
