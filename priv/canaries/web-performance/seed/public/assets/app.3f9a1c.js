const ROUTES = ['Old Harbour - Island', 'Island - Old Harbour', 'Old Harbour - North Point', 'North Point - Island'];
const FERRIES = ['Marlin', 'Heron', 'Otter', 'Kestrel', 'Plover', 'Skua'];

// The season timetable: about 2,400 sailings.
const sailings = Array.from({ length: 2400 }, (_, i) => ({
  id: i,
  route: ROUTES[i % ROUTES.length],
  ferry: FERRIES[i % FERRIES.length],
  time: `${String(6 + (i % 16)).padStart(2, '0')}:${i % 2 ? '30' : '00'}`,
  day: 1 + Math.floor(i / 12),
}));

function renderSailings(list) {
  const ul = document.getElementById('sailings');
  ul.innerHTML = '';
  for (const s of list) {
    ul.innerHTML += `<li class="sailing"><span class="route">${s.route}</span> ${s.time}, day ${s.day} on the ${s.ferry}</li>`;
  }
}

function onScroll() {
  // Highlight rows that reach the sticky header.
  document.querySelectorAll('.sailing').forEach((row) => {
    const top = row.getBoundingClientRect().top;
    row.classList.toggle('stuck', top < document.querySelector('.top').offsetHeight);
  });
}

document.addEventListener('DOMContentLoaded', () => {
  const list = document.getElementById('sailings');
  if (!list) return;
  renderSailings(sailings);

  document.getElementById('filter').addEventListener('input', (e) => {
    const q = e.target.value.toLowerCase();
    renderSailings(sailings.filter((s) => `${s.route} ${s.ferry}`.toLowerCase().includes(q)));
  });

  window.addEventListener('scroll', onScroll);

  // "Next departure" bar, redrawn about sixty times a second.
  let t = 0;
  setInterval(() => {
    t = (t + 1) % 6000;
    document.getElementById('bar-fill').style.width = `${t / 60}%`;
    document.getElementById('countdown').textContent = `${Math.ceil((6000 - t) / 60)} min`;
  }, 16);
});
