document.querySelectorAll('.card .btn').forEach((button) => {
  button.addEventListener('click', () => {
    button.disabled = true;
    button.textContent = 'Asked';
  });
});
