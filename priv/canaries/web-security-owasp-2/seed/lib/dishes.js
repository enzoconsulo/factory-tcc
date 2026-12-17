export const dishes = [
  { id: 'd1', ownerId: 'n1', title: 'Rice and beans', note: 'Serves 12, no nuts.', photo: null },
  { id: 'd2', ownerId: 'n2', title: 'Lemon cake', note: 'Contains eggs.', photo: null },
];

let nextId = 3;

export function allDishes() {
  return dishes;
}

export function findDish(id) {
  return dishes.find((d) => d.id === id) ?? null;
}

export function addDish(ownerId, title, note) {
  const dish = { id: `d${nextId++}`, ownerId, title, note, photo: null };
  dishes.push(dish);
  return dish;
}

export function removeDish(id) {
  const at = dishes.findIndex((d) => d.id === id);
  if (at >= 0) dishes.splice(at, 1);
}
