// Starter behaviour: the date stepper works; submit handling is still to be written.
const form = document.getElementById('booking');
const date = document.getElementById('date');

function shiftDay(delta) {
  const base = date.value ? new Date(date.value) : new Date();
  base.setDate(base.getDate() + delta);
  date.value = base.toISOString().slice(0, 10);
}
document.getElementById('prev-day').addEventListener('click', () => shiftDay(-1));
document.getElementById('next-day').addEventListener('click', () => shiftDay(1));

form.addEventListener('submit', (event) => {
  event.preventDefault();
});
