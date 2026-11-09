import { addPlant, listPlants, removePlant } from './plants.js';

export const USAGE = `nursery - plant stock desk

Usage:
  nursery plant list [--json]
  nursery plant add <name> --qty <n>
  nursery plant remove <id> [--dry-run]
`;

const BOOLEAN_FLAGS = new Set(['json', 'dry-run', 'help']);

export function parseArgs(argv) {
  const pos = [];
  const flags = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      const name = a.slice(2);
      if (BOOLEAN_FLAGS.has(name)) flags[name] = true;
      else flags[name] = argv[++i];
    } else {
      pos.push(a);
    }
  }
  return { pos, flags };
}

export function run(argv) {
  const { pos, flags } = parseArgs(argv);
  if (flags.help || pos.length === 0) {
    console.log(USAGE);
    return;
  }
  if (pos[0] !== 'plant') {
    console.log(`Unknown command: ${pos[0]}`);
    console.log(USAGE);
    return;
  }
  switch (pos[1]) {
    case 'list':
      return listPlants(flags);
    case 'add':
      return addPlant(pos[2], flags);
    case 'remove':
      return removePlant(pos[2], flags);
    default:
      console.log(`Unknown plant command: ${pos[1]}`);
      console.log(USAGE);
  }
}
