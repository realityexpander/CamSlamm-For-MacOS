(() => {
  'use strict';
  const find = (selector, parent = document) => parent.querySelector(selector);
  const all = (selector, parent = document) => Array.from(parent.querySelectorAll(selector));
  const icon = (button, name) => find('use', button).setAttribute('href', '#' + name);

  // Decorative sample waveform, drawn at the current preview size by CSS.
  const wave = find('.wave');
  for (const height of [14,29,44,27,17,35,58,78,45,23,36,71,100,80,60,31,52,35,21,47,72,90,63,37,19,30,55,41,19,25,13]) {
    const bar = document.createElement('i');
    bar.style.setProperty('--h', height + '%');
    wave.append(bar);
  }

  const menu = find('.nav-toggle');
  const nav = find('#navigation');
  function setMenu(open) {
    nav.classList.toggle('open', open);
    menu.setAttribute('aria-expanded', String(open));
    menu.setAttribute('aria-label', open ? 'Close navigation' : 'Open navigation');
    icon(menu, open ? 'close' : 'menu');
  }
  menu.addEventListener('click', () => setMenu(!nav.classList.contains('open')));
  document.addEventListener('click', event => {
    if (!menu.contains(event.target)) setMenu(false);
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && nav.classList.contains('open')) {
      setMenu(false);
      menu.focus();
    }
  });
  document.addEventListener('focusin', event => {
    if (!event.target.closest('.head')) setMenu(false);
  });
  matchMedia('(max-width:840px)').addEventListener('change', () => setMenu(false));

  for (const popup of all('dialog')) {
    find('.close', popup).addEventListener('click', () => popup.close());
    popup.addEventListener('click', e => {
      if (e.target !== popup) return;
      const b = popup.getBoundingClientRect();
      if (e.clientX < b.left || e.clientX > b.right || e.clientY < b.top || e.clientY > b.bottom) popup.close();
    });
  }
  const supportsDialog = typeof find('#store').showModal === 'function';
  const listing = find('meta[name="app-store-url"]').content.trim();
  for (const link of all('[data-download]')) {
    if (listing) {
      link.href = listing;
    } else if (supportsDialog) {
      link.setAttribute('aria-haspopup', 'dialog');
      link.addEventListener('click', e => {
        e.preventDefault();
        find('#store').showModal();
      });
    }
  }

  // Each story owns its real screenshot. In wide layouts, move those same
  // elements into a sticky column. On small screens they stay next to the text.
  const studio = find('#studio');
  const stage = find('.stage');
  const stories = all('.story');
  const shots = stories.map(story => find('.gallery', story));
  const lightbox = find('#lightbox');
  const preview = find('.preview');
  const publishing = find('#ai-tools');
  const pricing = find('#pricing');
  const reduce = matchMedia('(prefers-reduced-motion: reduce)');
  const wide = matchMedia('(min-width:841px) and (min-height:550px)');
  let staged, shown = -1, pending = 0;

  shots.forEach((shot, i) => {
    function enlarge() {
      const img = find('img', shot);
      if (!supportsDialog) return window.open(img.src, '_blank', 'noopener');
      const large = find('img', lightbox);
      large.src = img.src;
      large.alt = img.alt;
      lightbox.showModal();
    }
    shot.addEventListener('click', enlarge);
    find('.show-shot', stories[i]).addEventListener('click', enlarge);
  });

  function spotlight(index) {
    if (shown === index) return;
    shown = index;
    shots.forEach((shot, i) => {
      const active = i === index;
      stories[i].classList.toggle('current', active);
      shot.classList.toggle('front', active);
      shot.inert = !active;
      if (!active) shot.setAttribute('aria-hidden','true');
      else shot.removeAttribute('aria-hidden');
    });
  }

  // One frame per scroll update, with no scroll interception or timers.
  const clamp = value => Math.max(-1, Math.min(1, value));
  function move(el, property, v) {
    const next = v.toFixed(4);
    if (el.style.getPropertyValue(property) !== next) el.style.setProperty(property, next);
  }
  function paint() {
    pending = 0;
    if (reduce.matches) return;
    const height = window.innerHeight;
    const ratio = box => clamp((height - box.top * 2 - box.height) / (height + box.height));
    const heroBox = preview.getBoundingClientRect();
    const graphic = window.innerWidth > 840
      ? clamp(Math.max(0, window.scrollY) / Math.max(1, heroBox.height + heroBox.top + window.scrollY))
      : ratio(heroBox);
    const boxes = stories.map(story => story.getBoundingClientRect());
    const aiY = ratio(publishing.getBoundingClientRect());
    const priceY = ratio(pricing.getBoundingClientRect());

    move(preview, '--flow', graphic);
    if (staged) {
      // Advance at the midpoint between two story headings, in either direction.
      const at = height * .5;
      let index = 0;
      for (let i = 1; i < boxes.length; i++) {
        if (boxes[i].top <= at) index = i;
      }
      if (!lightbox.open && index !== shown) {
        const focused = stage.contains(document.activeElement);
        spotlight(index);
        if (focused) shots[index].focus({preventScroll:true});
      }
      const box = boxes[shown];
      move(stage,'--flow',clamp((at - box.top - box.height / 2) / box.height));
    } else {
      boxes.forEach((box, i) => move(shots[i], '--flow', ratio(box)));
    }
    move(publishing,'--flow',aiY);
    move(pricing,'--flow',priceY);
  }
  function schedule() {
    if (!pending && !reduce.matches) pending = requestAnimationFrame(paint);
  }
  function layout() {
    const next = wide.matches && !reduce.matches;
    if (staged !== next) {
      staged = next;
      studio.classList.toggle('staged', staged);
      shots.forEach((shot, i) => {
        (staged ? stage : stories[i]).append(shot);
        shot.style.removeProperty('--flow');
        shot.classList.remove('front');
        shot.inert = false;
        shot.removeAttribute('aria-hidden');
        stories[i].classList.remove('current');
      });
      shown = -1;
      if (staged) spotlight(0);
    }
    if (staged) {
      const height = Math.min(stage.clientWidth * 1.06, window.innerHeight * .76);
      studio.style.setProperty('--stage-h', Math.round(height) + 'px');
    }
    schedule();
  }
  window.addEventListener('scroll', schedule, {passive:true});
  window.addEventListener('resize', layout, {passive:true});
  window.addEventListener('pageshow', layout);
  stage.addEventListener('focusout', schedule);
  lightbox.addEventListener('close', schedule);
  reduce.addEventListener('change',layout);
  wide.addEventListener('change',layout);
  layout();
  document.fonts.ready.then(schedule);

  // A self-contained, silent product walkthrough. All steps are also manually selectable.
  const tour = find('#tour');
  const launch = find('#launch-tour');
  const playback = find('#playback');
  const slides = all('.slide', tour);
  const steps = all('.steps button', tour);
  const captions = [
    'Choose a camera, share a window, or combine both. Record up to 4K and save the video on your Mac.',
    'Balance each microphone against system audio. Preview a new scene, then switch to it during the take.',
    'Transcribe on your Mac. With your own OpenAI or Gemini API key, create a thumbnail and draft a title and description.',
    'Check the title, chapters, and thumbnail in your upload queue. Choose privacy and timing. Nothing uploads until you approve it.'
  ];
  const duration = 7600;
  let current = 0, elapsed = 0, started = 0, frame = 0, playing = false;
  const draw = () => {
    const percent = Math.min(elapsed / duration, 1) * 100;
    steps[current].style.setProperty('--progress', percent + '%');
  };
  function select(index) {
    current = index;
    elapsed = 0;
    started = performance.now();
    slides.forEach((slide, i) => {
      slide.hidden = i !== index;
      if (i === index) steps[i].setAttribute('aria-current','step');
      else steps[i].removeAttribute('aria-current');
      steps[i].style.setProperty('--progress', i < index ? '100%' : '0%');
    });
    find('#caption').textContent = captions[current];
  }
  function tick(now) {
    if (!playing) return;
    elapsed = Math.max(0, now - started);
    draw();
    if (elapsed >= duration) {
      if (current === steps.length - 1) return play(false);
      select(current + 1);
    }
    frame = requestAnimationFrame(tick);
  }
  function play(active) {
    cancelAnimationFrame(frame);
    if (active && elapsed >= duration && current === steps.length - 1) select(0);
    playing = active;
    icon(playback, active ? 'pause' : 'play');
    playback.setAttribute('aria-label', active ? 'Pause tour' : (elapsed >= duration ? 'Replay tour' : 'Play tour'));
    if (active) {
      started = performance.now() - elapsed;
      frame = requestAnimationFrame(tick);
    }
  }
  if (supportsDialog) {
    launch.setAttribute('aria-haspopup','dialog');
    launch.addEventListener('click', e => {
      e.preventDefault();
      select(0);
      tour.showModal();
      play(!matchMedia('(prefers-reduced-motion: reduce)').matches);
    });
    steps.forEach((button, i) => button.addEventListener('click', () => {
      select(i);
      play(playing);
    }));
    playback.addEventListener('click', () => play(!playing));
    tour.addEventListener('close', () => play(false));
    document.addEventListener('visibilitychange', () => {
      if (document.hidden && tour.open) play(false);
    });
  }
})();
