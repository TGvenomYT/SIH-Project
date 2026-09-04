import { supabase } from './supabaseClient.js';

const SEND_DELAY_MS = 1400;

// Same fallback used by the victim app widget — Zone A's centroid.
const FALLBACK = { lat: 20.5937, lng: 78.9629 };

const stages = {
  form: document.getElementById('bystander-stage-form'),
  sending: document.getElementById('bystander-stage-sending'),
  sent: document.getElementById('bystander-stage-sent'),
};

const chipRow = document.getElementById('bystander-chips');
const noteInput = document.getElementById('bystander-note');
const submitBtn = document.getElementById('bystander-submit');
const resetBtn = document.getElementById('bystander-reset');
const toggleBtn = document.getElementById('bystander-toggle');
const toggleIcon = document.getElementById('bystander-toggle-icon');
const phone = document.getElementById('bystander-phone');

const selectedChips = new Set();

function showStage(name) {
  for (const [key, el] of Object.entries(stages)) {
    el.classList.toggle('hidden', key !== name);
  }
}

chipRow.addEventListener('click', (event) => {
  const chip = event.target.closest('.chip');
  if (!chip) return;
  const label = chip.dataset.chip;
  if (selectedChips.has(label)) {
    selectedChips.delete(label);
    chip.classList.remove('active');
  } else {
    selectedChips.add(label);
    chip.classList.add('active');
  }
});

function getPosition() {
  return new Promise((resolve, reject) => {
    if (!navigator.geolocation) {
      reject(new Error('Geolocation unsupported'));
      return;
    }
    navigator.geolocation.getCurrentPosition((pos) => resolve(pos.coords), reject, {
      enableHighAccuracy: true,
      timeout: 4000,
    });
  });
}

function smallJitterDeg() {
  return (Math.random() - 0.5) * 2 * (60 / 111320);
}

function resetForm() {
  selectedChips.clear();
  chipRow.querySelectorAll('.chip.active').forEach((c) => c.classList.remove('active'));
  noteInput.value = '';
  showStage('form');
}

submitBtn.addEventListener('click', async () => {
  showStage('sending');

  let coords = null;
  try {
    coords = await getPosition();
  } catch {
    // Denied/unavailable — fall back rather than block the demo on a permission prompt.
  }

  const lat = coords ? coords.latitude : FALLBACK.lat + smallJitterDeg();
  const lng = coords ? coords.longitude : FALLBACK.lng + smallJitterDeg();
  // Only cap against absurd outliers — clamping this low was hiding exactly the
  // kind of coarse, network-based fix a laptop with no GPS chip returns.
  const accuracy_m = coords?.accuracy ? Math.min(Math.round(coords.accuracy), 5000) : 35;
  const nowIso = new Date().toISOString();

  const tags = [...selectedChips].join(', ');
  const freeText = noteInput.value.trim();
  const note = [tags, freeText].filter(Boolean).join(' — ') || null;

  const { error } = await supabase.from('devices').insert({
    label: `Bystander report`,
    zone: 'Bystander Report',
    lat,
    lng,
    accuracy_m,
    note,
    last_touch_at: nowIso,
    last_motion_at: nowIso,
  });

  await new Promise((r) => setTimeout(r, SEND_DELAY_MS));

  if (error) {
    console.error(error);
    alert('Could not send the report — check the browser console.');
    showStage('form');
    return;
  }

  showStage('sent');
});

resetBtn.addEventListener('click', resetForm);

toggleBtn.addEventListener('click', () => {
  const collapsed = phone.classList.toggle('collapsed');
  toggleBtn.setAttribute('aria-expanded', String(!collapsed));
  toggleIcon.innerHTML = collapsed ? '&#9650;' : '&#9660;';
});
