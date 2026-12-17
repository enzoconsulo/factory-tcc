// Starter: the table renders. Filtering, export and the "New shipment" action are still to be written.
const SHIPMENTS = [
  { carrier: 'Northline', tracking: 'NL-48213', parcels: 2, weight: 3.4, cost: 18.5, status: 'in transit' },
  { carrier: 'Harbor Express', tracking: 'HX-90017', parcels: 1, weight: 0.8, cost: 7.25, status: 'delivered' },
  { carrier: 'Northline', tracking: 'NL-48990', parcels: 5, weight: 12.1, cost: 64, status: 'late' },
  { carrier: 'Quickpost', tracking: 'QP-33102', parcels: 1, weight: 1.2, cost: 9.9, status: 'in transit' },
];

// In production this is a network call: it takes a moment, it can answer with an empty list and it can fail.
function loadShipments() {
  return new Promise((resolve, reject) => {
    setTimeout(() => (Math.random() < 0.1 ? reject(new Error('503')) : resolve(SHIPMENTS)), 600);
  });
}

const rows = document.getElementById('rows');

function render(list) {
  rows.innerHTML = '';
  for (const s of list) {
    const tr = document.createElement('tr');
    tr.innerHTML =
      `<td>${s.carrier}</td>` +
      `<td><a class="track" href="#${s.tracking}">${s.tracking}</a></td>` +
      `<td>${s.parcels}</td><td>${s.weight}</td><td>${s.cost}</td>` +
      `<td><span class="badge ${s.status === 'late' ? 'late' : ''}">${s.status}</span></td>`;
    rows.append(tr);
  }
}

loadShipments().then(render);
