import { paint } from './color.js';
import { load, save } from './store.js';

export function listMembers(flags) {
  const { members } = load();
  const shown = flags.all ? members : members.filter((m) => m.active);
  const width = Math.max(4, ...shown.map((m) => m.name.length));
  console.log(paint.header(` ${'ID'.padEnd(4)}${'NAME'.padEnd(width + 2)}JOINED    `));
  for (const m of shown) {
    const line = ` ${String(m.id).padEnd(4)}${m.name.padEnd(width + 2)}${m.joined}`;
    console.log(m.active ? line : paint.red(line));
  }
  console.log(paint.dim(`${shown.length} members`));
  return 0;
}

export function addShift([id, hours], flags) {
  const data = load();
  const member = data.members.find((m) => m.id === Number(id));
  if (!member) throw new Error(`no member with id ${id}`);
  const h = Number(hours);
  if (!Number.isFinite(h) || h <= 0) throw new Error(`hours must be a positive number, got ${hours}`);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(flags.date ?? '')) throw new Error('--date YYYY-MM-DD is required');
  data.shifts.push({ member: member.id, date: flags.date, hours: h });
  save(data);
  console.log(paint.accent(`Recorded ${h} h for ${member.name} on ${flags.date}`));
  return 0;
}
