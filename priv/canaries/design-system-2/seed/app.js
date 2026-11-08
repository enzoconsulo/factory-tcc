document.querySelectorAll('.shift .join').forEach((button) => {
  button.addEventListener('click', () => {
    button.disabled = true;
    button.textContent = 'Signed up';
  });
});
