import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const DEFAULT = fileURLToPath(new URL('../data/coop.json', import.meta.url));
const file = () => process.env.COOP_DATA || DEFAULT;

export const load = () => JSON.parse(readFileSync(file(), 'utf8'));
export const save = (data) => writeFileSync(file(), `${JSON.stringify(data, null, 2)}\n`);
