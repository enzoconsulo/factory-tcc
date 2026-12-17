const TOOLS = [
  { name: 'Hedge trimmer', category: 'garden', available: true },
  { name: 'Lawn aerator', category: 'garden', available: false },
  { name: 'Jigsaw', category: 'woodwork', available: true },
  { name: 'Orbital sander', category: 'woodwork', available: true },
  { name: 'Pasta machine', category: 'kitchen', available: false },
  { name: 'Dehydrator', category: 'kitchen', available: true },
];

const accountButton = document.getElementById('account-button');
const menu = document.getElementById('account-menu');
const filtersButton = document.getElementById('filters-button');
const panel = document.getElementById('filters-panel');

function setMenu(open) {
  menu.hidden = !open;
  accountButton.setAttribute('aria-expanded', String(open));
}

function setPanel(open) {
  panel.hidden = !open;
  filtersButton.setAttribute('aria-expanded', String(open));
  if (open) panel.querySelector('input').focus();
  else filtersButton.focus();
}

accountButton.addEventListener('click', () => setMenu(menu.hidden));
filtersButton.addEventListener('click', () => setPanel(panel.hidden));
document.getElementById('filters-close').addEventListener('click', () => setPanel(false));

document.addEventListener('click', (event) => {
  if (!menu.hidden && !event.target.closest('.account')) setMenu(false);
});

document.addEventListener('keydown', (event) => {
  if (event.key !== 'Escape') return;
  if (!menu.hidden) setMenu(false);
  if (!panel.hidden) setPanel(false);
});

function render() {
  const categories = [...panel.querySelectorAll('input[name="category"]:checked')].map((i) => i.value);
  const onlyAvailable = document.getElementById('available').checked;
  const shown = TOOLS.filter(
    (t) => (categories.length === 0 || categories.includes(t.category)) && (!onlyAvailable || t.available),
  );
  document.getElementById('tools').innerHTML = shown
    .map((t) => `<li class="tool"><h3>${t.name}</h3><p>${t.available ? 'Available' : 'On loan'}</p></li>`)
    .join('');
  document.getElementById('count').textContent = `${shown.length} tools`;
}

panel.addEventListener('change', render);
render();
