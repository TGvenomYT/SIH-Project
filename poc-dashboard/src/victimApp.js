import { supabase } from './supabaseClient.js';

const HOLD_MS = 2500;
const CANCEL_WINDOW_MS = 5000;
const SEND_DELAY_MS = 1600; // so "relaying" reads as a real hop, not an instant fetch

// Zone A's centroid — used only if the browser denies/lacks geolocation.
const FALLBACK = { lat: 13.085, lng: 80.2101 };

const toggleBtn = document.getElementById('victim-toggle');
const toggleIcon = document.getElementById('victim-toggle-icon');
const phone = document.getElementById('victim-phone');
const phoneBody = document.querySelector('.phone-body');

const stages = {
  idle: document.getElementById('sos-stage-idle'),
  confirm: document.getElementById('sos-stage-confirm'),
  sending: document.getElementById('sos-stage-sending'),
  delivered: document.getElementById('sos-stage-delivered'),
};

const sosButton = document.getElementById('sos-button');
const sosRingFg = document.getElementById('sos-ring-fg');
const cancelBtn = document.getElementById('sos-cancel');
const cancelRingFg = document.getElementById('cancel-ring-fg');
const resetBtn = document.getElementById('sos-reset');

let holdTimer = null;
let cancelTimer = null;

function showStage(name) {
  for (const [key, el] of Object.entries(stages)) {
    el.classList.toggle('hidden', key !== name);
  }
}

function beep(freq, duration, delay) {
  setTimeout(() => {
    try {
      const ctx = new (window.AudioContext || window.webkitAudioContext)();
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.frequency.value = freq;
      osc.connect(gain);
      gain.connect(ctx.destination);
      gain.gain.setValueAtTime(0.15, ctx.currentTime);
      osc.start();
      osc.stop(ctx.currentTime + duration / 1000);
      osc.onended = () => ctx.close();
    } catch {
      // Web Audio blocked or unsupported — the vibration + visual feedback still land.
    }
  }, delay);
}

function fireFeedback() {
  navigator.vibrate?.([200, 100, 200, 100, 400]);
  beep(880, 150, 0);
  beep(880, 150, 250);
  phoneBody.classList.add('shake');
  setTimeout(() => phoneBody.classList.remove('shake'), 400);
}

function getOrCreateDemoDeviceId() {
  let id = localStorage.getItem('flatline-demo-device-id');
  if (!id) {
    id = crypto.randomUUID();
    localStorage.setItem('flatline-demo-device-id', id);
  }
  return id;
}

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

function resetToIdle() {
  clearTimeout(holdTimer);
  clearTimeout(cancelTimer);
  sosRingFg.classList.remove('filling');
  cancelRingFg.classList.remove('filling');
  showStage('idle');
}

async function sendSOS() {
  showStage('sending');

  const deviceId = getOrCreateDemoDeviceId();
  let coords = null;
  try {
    coords = await getPosition();
  } catch {
    // Denied, timed out, or unsupported — fall back to a mock coordinate rather
    // than blocking the demo on a permission prompt.
  }

  const lat = coords ? coords.latitude : FALLBACK.lat + smallJitterDeg();
  const lng = coords ? coords.longitude : FALLBACK.lng + smallJitterDeg();
  const accuracy_m = coords?.accuracy ? Math.min(Math.round(coords.accuracy), 500) : 14;
  const nowIso = new Date().toISOString();

  const { error } = await supabase.from('devices').upsert({
    id: deviceId,
    label: 'SOS — Victim App',
    zone: 'Live SOS',
    lat,
    lng,
    accuracy_m,
    battery_pct: 22,
    last_touch_at: nowIso,
    last_motion_at: nowIso,
  });

  await new Promise((r) => setTimeout(r, SEND_DELAY_MS));

  if (error) {
    console.error(error);
    alert('Could not send the SOS — check the browser console.');
    resetToIdle();
    return;
  }

  showStage('delivered');
}

sosButton.addEventListener('pointerdown', () => {
  sosRingFg.classList.add('filling');
  holdTimer = setTimeout(() => {
    sosRingFg.classList.remove('filling');
    fireFeedback();
    showStage('confirm');
    cancelRingFg.classList.add('filling');
    cancelTimer = setTimeout(sendSOS, CANCEL_WINDOW_MS);
  }, HOLD_MS);
});

['pointerup', 'pointerleave', 'pointercancel'].forEach((evt) =>
  sosButton.addEventListener(evt, () => {
    clearTimeout(holdTimer);
    sosRingFg.classList.remove('filling');
  })
);

cancelBtn.addEventListener('click', resetToIdle);
resetBtn.addEventListener('click', resetToIdle);

toggleBtn.addEventListener('click', () => {
  const collapsed = phone.classList.toggle('collapsed');
  toggleBtn.setAttribute('aria-expanded', String(!collapsed));
  toggleIcon.innerHTML = collapsed ? '&#9650;' : '&#9660;';
});
