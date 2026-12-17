import { addShift, listMembers } from './members.js';

export const USAGE = `coop - work hours desk

Usage:
  coop member list [--all]
  coop shift add <member-id> <hours> --date <YYYY-MM-DD>
`;

const BOOLEAN_FLAGS = new Set(['all', 'help']);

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
    process.stdout.write(USAGE);
    return 0;
  }
  const command = pos.slice(0, 2).join(' ');
  switch (command) {
    case 'member list':
      return listMembers(flags);
    case 'shift add':
      return addShift(pos.slice(2), flags);
    default:
      process.stderr.write(`Unknown command: ${command}\n${USAGE}`);
      return 2;
  }
}
