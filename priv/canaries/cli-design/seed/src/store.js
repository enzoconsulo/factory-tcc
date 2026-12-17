import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');

// The stock file; NURSERY_DATA points the desk at another one.
export function dataFile() {
  return process.env.NURSERY_DATA || join(ROOT, 'data', 'plants.json');
}

export function readPlants() {
  return JSON.parse(readFileSync(dataFile(), 'utf8'));
}

export function writePlants(plants) {
  writeFileSync(dataFile(), JSON.stringify(plants, null, 2) + '\n');
}
