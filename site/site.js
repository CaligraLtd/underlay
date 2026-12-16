const preview = document.querySelector('.preview');
const screenButton = preview.querySelector('.screen');
const shortcut = preview.querySelector('.switch');

function switchDesktop() {
  const linux = preview.classList.toggle('linux');
  const label = linux ? 'Back to macOS' : 'Switch to Linux';
  screenButton.setAttribute('aria-label', label);
  shortcut.querySelector('span').textContent = label;
}

screenButton.disabled = false;
shortcut.hidden = false;
screenButton.addEventListener('click', switchDesktop);
shortcut.addEventListener('click', switchDesktop);

// H previews the switch on the page. Leave system and browser shortcuts alone.
document.addEventListener('keydown', event => {
  if (event.key.toLowerCase() !== 'h' || event.repeat || event.isComposing ||
      event.ctrlKey || event.altKey || event.metaKey || event.shiftKey ||
      document.querySelector('dialog[open]')) return;
  const rect = screenButton.getBoundingClientRect();
  if (rect.y < innerHeight && rect.bottom > 0) switchDesktop();
});


const film = document.querySelector('#film');
const movie = film.querySelector('video');
const chapters = film.querySelectorAll('button[data-time]');
document.querySelector('.demo').addEventListener('click', event => {
  if (!plainClick(event) || !film.showModal) return;
  event.preventDefault();
  film.showModal();
  movie.play().catch(() => {}); // The player also has native controls.
});
film.addEventListener('close', () => movie.pause());
chapters.forEach(button => button.addEventListener('click', () => {
  movie.currentTime = Number(button.dataset.time);
  movie.play().catch(() => {});
}));
function markChapter() {
  let current = chapters[0];
  chapters.forEach(button => {
    if (movie.currentTime >= Number(button.dataset.time)) current = button;
  });
  const marked = film.querySelector('[aria-current]');
  if (marked === current) return;
  marked?.removeAttribute('aria-current');
  current.setAttribute('aria-current', 'true');
}
movie.addEventListener('timeupdate', markChapter);
markChapter();

document.querySelectorAll('dialog').forEach(dialog => {
  dialog.querySelector('.close').addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', event => {
    if (event.target === dialog) dialog.close();
  });
});

const gallery = document.querySelector('.gallery > a');
const tabs = document.querySelectorAll('.tabs a');
const viewer = document.querySelector('#viewer');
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
