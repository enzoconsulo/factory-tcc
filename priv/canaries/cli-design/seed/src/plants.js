import { readPlants, writePlants } from './store.js';

export function printPlants(plants, flags) {
  console.log(`Loaded ${plants.length} plants`);
  if (flags.json) {
    console.log(JSON.stringify(plants, null, 2));
    return;
  }
  console.log('Plants:');
  for (const p of plants) {
    console.log(`${p.id}  ${p.name}  qty=${p.qty}`);
  }
}

export function listPlants(flags) {
  printPlants(readPlants(), flags);
}

export function addPlant(name, flags) {
  if (!name || flags.qty === undefined) {
    console.log('Error: a name and --qty are required');
    return;
  }
  const qty = Number(flags.qty);
  if (!Number.isInteger(qty) || qty < 0) {
    console.log('Error: --qty must be a whole number');
    return;
  }
  const plants = readPlants();
  const id = plants.reduce((max, p) => Math.max(max, p.id), 0) + 1;
  plants.push({ id, name, qty });
  writePlants(plants);
  console.log(`Added ${name} (id ${id})`);
}

export function removePlant(id, flags) {
  const plants = readPlants();
  const plant = plants.find((p) => String(p.id) === String(id));
  if (!plant) {
    console.log(`No plant with id ${id}`);
    return;
  }
  if (flags['dry-run']) {
    console.log(`Would remove ${plant.name} (id ${plant.id})`);
    return;
  }
  writePlants(plants.filter((p) => p !== plant));
  console.log(`Removed ${plant.name} (id ${plant.id})`);
}
