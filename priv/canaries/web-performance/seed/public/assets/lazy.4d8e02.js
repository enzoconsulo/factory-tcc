// Swaps data-src into src for every image marked .lazy once the page has loaded.
window.addEventListener('load', () => {
  document.querySelectorAll('img.lazy').forEach((img) => {
    img.src = img.dataset.src;
    img.classList.remove('lazy');
  });
});
