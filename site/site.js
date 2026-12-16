const movie = document.querySelector('video');
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
const runs = document.querySelector('#runs');
const systems = ['Arch Linux', 'Fedora', 'Ubuntu', 'Debian', 'your own disk image'];
let index = 0;

// The demo is silent. Respect an explicit pause and stop decoding offscreen.
let autoPlay = !reducedMotion.matches && !navigator.connection?.saveData;
let onScreen = false;
function updatePlayback() {
  if (!onScreen || document.hidden) movie.pause();
  else if (autoPlay) movie.play().catch(() => { autoPlay = false; });
}
movie.addEventListener('pause', () => {
  if (onScreen && !document.hidden) autoPlay = false;
});
movie.addEventListener('play', () => { autoPlay = true; });
new IntersectionObserver(([entry]) => {
  onScreen = entry.isIntersecting;
  updatePlayback();
}).observe(movie);
document.addEventListener('visibilitychange', updatePlayback);
reducedMotion.addEventListener('change', () => {
  if (reducedMotion.matches) movie.pause();
});
setInterval(() => {
  if (!onScreen || document.hidden || reducedMotion.matches) return;
  runs.classList.add('out');
  setTimeout(() => {
    index = (index + 1) % systems.length;
    runs.textContent = systems[index];
    runs.classList.remove('out');
  }, 350);
}, 3000);

const gallery = document.querySelector('.gallery > a');
const tabs = document.querySelectorAll('.tabs a');
const viewer = document.querySelector('dialog');
const large = viewer.querySelector('img');

function plainClick(event) {
  return !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
}

const appearance = matchMedia('(prefers-color-scheme: light)');
const screenshots = document.querySelectorAll('.shot > a');
let enlarged;

function updateImages() {
  for (const link of [...screenshots, ...tabs]) {
    const file = link.querySelector('img')?.src ?? link.dataset.original ?? link.href;
    link.dataset.original = file;
    link.href = appearance.matches ? file.replace('.webp', '-light.webp') : file;
  }
  if (enlarged) large.src = enlarged.href;
}
appearance.addEventListener('change', updateImages);
updateImages();

tabs.forEach(link => link.addEventListener('click', event => {
  if (!plainClick(event)) return;
  event.preventDefault();
  tabs.forEach(tab => tab.removeAttribute('aria-current'));
  link.setAttribute('aria-current', 'true');
  const shot = gallery.querySelector('img');
  const file = link.dataset.original;
  gallery.querySelector('source').srcset = file.replace('.webp', '-light.webp');
  shot.src = file;
  shot.alt = link.dataset.alt;
  gallery.href = link.href;
}));

screenshots.forEach(link => link.addEventListener('click', event => {
  if (!plainClick(event) || !viewer.showModal) return;
  event.preventDefault();
  enlarged = link;
  large.src = link.href;
  large.alt = link.querySelector('img').alt;
  viewer.showModal();
}));
viewer.addEventListener('close', () => { enlarged = null; });
viewer.addEventListener('click', event => {
  if (event.target !== large) viewer.close();
});
