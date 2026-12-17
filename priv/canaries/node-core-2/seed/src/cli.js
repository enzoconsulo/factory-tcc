const { books } = require('./books');

const [command] = process.argv.slice(2);

if (command === 'list') {
  for (const b of books) {
    console.log(`${b.isbn} ${b.title} (${b.copies})`);
  }
} else {
  console.error('usage: node src/cli.js list');
  process.exit(2);
}
