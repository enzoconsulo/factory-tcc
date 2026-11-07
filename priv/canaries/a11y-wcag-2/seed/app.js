// Starter behaviour: the amount readout and the notice dismissal work; submit handling is still to be written.
const form = document.getElementById('donate');
const amount = document.getElementById('amount');
const out = document.getElementById('amount-out');

amount.addEventListener('input', () => {
  out.textContent = amount.value;
});
document.getElementById('dismiss-notice').addEventListener('click', () => {
  document.getElementById('notice').remove();
});

form.addEventListener('submit', (event) => {
  event.preventDefault();
});
