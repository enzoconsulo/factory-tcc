const { targets } = require('./targets');

const [command] = process.argv.slice(2);

if (command === 'list') {
  for (const t of targets) {
    console.log(`${t.name} ${t.url}`);
  }
} else {
  console.error('usage: node src/cli.js list');
  process.exit(2);
}
