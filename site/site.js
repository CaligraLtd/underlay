const screenLink = document.querySelector('.screen');
const guest = screenLink.querySelector('.guest');
const switcher = document.querySelector('.switch');
const choices = switcher.querySelectorAll('button');

function showDesktop(linux) {
  guest.hidden = !linux;
  screenLink.querySelector('img').setAttribute('aria-hidden', String(linux));
  screenLink.setAttribute('aria-label', linux ? 'Return to the Underlay library' : 'Switch to the Fedora desktop');
  screenLink.href = linux ? 'media/library.webp' : guest.src;
  choices[0].setAttribute('aria-pressed', String(!linux));
  choices[1].setAttribute('aria-pressed', String(linux));
}

function followHere(event) {
  return !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
}

screenLink.addEventListener('click', event => {
  if (!followHere(event)) return;
  event.preventDefault();
  showDesktop(guest.hidden);
});
choices.forEach((choice, i) => choice.addEventListener('click', () => showDesktop(i === 1)));
showDesktop(false);
switcher.hidden = false;

// Keep the open description beside the corresponding screenshot on wide
// screens. On small screens the screenshot lives inside its own details.
const tour = document.querySelector('.tour');
const topics = tour.querySelectorAll('details');
const preview = tour.querySelector('.tour-shot');
const wide = matchMedia('(min-width: 981px)');

function selectTopic(item) {
  const img = item.querySelector('img');
  preview.href = img.src;
  preview.querySelector('img').src = img.src;
  preview.querySelector('img').alt = img.alt;
  preview.setAttribute('aria-label', 'Enlarge screenshot. ' + img.alt);
}

topics.forEach(item => {
  item.querySelector('summary').addEventListener('click', event => {
    if (wide.matches && item.open) event.preventDefault();
  });
  item.addEventListener('toggle', () => {
    if (item.open) selectTopic(item);
  });
});
wide.addEventListener('change', () => {
  if (wide.matches && !tour.querySelector('details[open]')) topics[0].open = true;
});
selectTopic(topics[0]);
tour.classList.add('enhanced');
preview.hidden = false;

const dialog = document.querySelector('dialog');
const movie = dialog.querySelector('video');
const photo = dialog.querySelector('img');

function view(event) {
  if (!followHere(event) || !dialog.showModal) return;
  event.preventDefault();
  const link = event.currentTarget;
  const demo = link.hasAttribute('data-play');
  movie.hidden = !demo;
  dialog.querySelector('p').hidden = !demo;
  photo.hidden = demo;
  if (demo) {
    movie.src = link.href;
    movie.poster = 'media/preview.jpg';
  } else {
    photo.src = link.href;
    photo.alt = link.querySelector('img').alt;
  }
  dialog.querySelector('strong').textContent = demo ? 'Fedora 45 running in Underlay' : 'Underlay 0.3.0';
  dialog.showModal();
  if (demo) movie.play().catch(() => { /* Playback is also available through native controls. */ });
}

document.querySelectorAll('[data-play], .tour a').forEach(link => link.addEventListener('click', view));
dialog.querySelector('button').addEventListener('click', () => dialog.close());
dialog.addEventListener('click', event => {
  if (event.target === dialog) dialog.close();
});
dialog.addEventListener('close', () => {
  if (!movie.hasAttribute('src')) return;
  movie.pause();
  movie.removeAttribute('src');
  movie.load();
});
