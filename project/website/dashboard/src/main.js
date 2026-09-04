import './style.css';
import 'leaflet/dist/leaflet.css';
import L from 'leaflet';
import { supabase } from './supabaseClient.js';
import { getSession, getProfile, signUp, signIn, signOut, onAuthStateChange } from './auth.js';
import {
  fetchIncidents,
  fetchIncidentCheckins,
  acknowledgeIncident,
  dispatchIncident,
  resolveIncident,
  reopenIncident,
  startBackgroundPolling,
  subscribeIncidents,
  subscribeIncidentCheckins,
} from './incidents.js';
import { fetchRiskZones, setZoneActive, setZoneSeverity, declareZone, subscribeRiskZones } from './riskZones.js';
import {
  fetchSafePoints,
  addSafePoint,
  deleteSafePoint,
  subscribeSafePoints,
  SAFE_POINT_ICONS,
  SAFE_POINT_LABEL,
  escapeHtml,
  escapeAttr,
} from './safePoints.js';
import { fetchZoneExceptions, addZoneException, deleteZoneException, subscribeZoneExceptions } from './zoneExceptions.js';

const COLORS = {
  sos: '#d6489a',
  bystander: '#5b8def',
  cluster: '#e2603f',
  clusterLow: '#8a5a4a',
};

const SOURCE_LABEL = { sos: 'SOS', bystander: 'Bystander report', cluster: 'Distress cluster' };
const STATUS_LABEL = { new: 'New', acknowledged: 'Acknowledged', dispatched: 'Team dispatched', resolved: 'Resolved', cancelled: 'Cancelled' };
const NEXT_ACTION = {
  new: { label: 'Acknowledge', fn: acknowledgeIncident },
  acknowledged: { label: 'Dispatch team', fn: dispatchIncident },
  dispatched: { label: 'Mark resolved', fn: resolveIncident },
};

// ─────────────────────────────────────────────────────────────────────────
// Toasts — surfaced for events an officer should notice even while looking
// away (a new incident, an escalation), not for actions the officer just
// took themselves (see notifyIncidentChanges below for what qualifies).
// ─────────────────────────────────────────────────────────────────────────

const toastStack = document.getElementById('toast-stack');
const TOAST_DURATION_MS = 6000;

function showToast(message, variant = 'default') {
  const el = document.createElement('div');
  el.className = `toast toast-${variant}`;
  el.innerHTML =
    `<span class="toast-dot"></span><span class="toast-body">${message}</span>` +
    `<button type="button" class="toast-close" aria-label="Dismiss">&times;</button>`;
  const dismiss = () => {
    el.classList.add('toast-out');
    setTimeout(() => el.remove(), 200);
  };
  el.querySelector('.toast-close').addEventListener('click', dismiss);
  toastStack.appendChild(el);
  setTimeout(dismiss, TOAST_DURATION_MS);
}

// ─────────────────────────────────────────────────────────────────────────
// Auth gating
// ─────────────────────────────────────────────────────────────────────────

const authScreen = document.getElementById('auth-screen');
const appEl = document.getElementById('app');
const tabLogin = document.getElementById('tab-login');
const tabSignup = document.getElementById('tab-signup');
const loginForm = document.getElementById('login-form');
const signupForm = document.getElementById('signup-form');
const loginError = document.getElementById('login-error');
const signupError = document.getElementById('signup-error');

let appStarted = false;
let currentProfile = null;
// True while a signup submit is actively being processed — see
// handleSession() below for why this matters (a real race found via E2E
// testing: onAuthStateChange's SIGNED_IN handler can fire and check for
// the fl_profiles row before signUp()'s own insert of that row has
// actually landed, especially under connection contention with its own
// retry reads — this flag lets that premature check back off silently
// instead of showing a false "no profile" error and getting stuck there).
let signupInFlight = false;

// Handles startApp() creates that must be torn down on sign-out — without
// this, a logout->login cycle in the same tab leaks the 25s poll interval
// and 3 realtime subscriptions from the old session forever (they fail
// harmlessly once signed out, but never stop retrying), AND a second
// startApp() call throws ("Map container is already initialized") since
// Leaflet refuses to re-init the same #map element without map.remove()
// first — appStarted is reset to false on sign-out (see handleSession
// below), so a real re-login WOULD hit that crash without this cleanup.
let activeMap = null;
let activePollId = null;
let activeChannels = [];

function stopApp() {
  if (activePollId != null) {
    clearInterval(activePollId);
    activePollId = null;
  }
  for (const channel of activeChannels) supabase.removeChannel(channel);
  activeChannels = [];
  if (activeMap) {
    activeMap.remove();
    activeMap = null;
  }
}

function showTab(tab) {
  tabLogin.classList.toggle('active', tab === 'login');
  tabSignup.classList.toggle('active', tab === 'signup');
  loginForm.classList.toggle('hidden', tab !== 'login');
  signupForm.classList.toggle('hidden', tab !== 'signup');
}
tabLogin.addEventListener('click', () => showTab('login'));
tabSignup.addEventListener('click', () => showTab('signup'));

loginForm.addEventListener('submit', async (e) => {
  e.preventDefault();
  loginError.classList.add('hidden');
  const submitBtn = loginForm.querySelector('.auth-submit');
  submitBtn.disabled = true;
  try {
    await signIn({
      email: document.getElementById('login-email').value.trim(),
      password: document.getElementById('login-password').value,
    });
  } catch (err) {
    loginError.textContent = err.message ?? 'Could not log in.';
    loginError.classList.remove('hidden');
  } finally {
    submitBtn.disabled = false;
  }
});

signupForm.addEventListener('submit', async (e) => {
  e.preventDefault();
  signupError.classList.add('hidden');
  // Guards against a double-click firing two concurrent signups for the
  // same email — the second would otherwise race auth.signUp() and then
  // collide on the fl_profiles insert (id is its primary key).
  const submitBtn = signupForm.querySelector('.auth-submit');
  submitBtn.disabled = true;
  signupInFlight = true;
  try {
    const session = await signUp({
      fullName: document.getElementById('signup-name').value.trim(),
      station: document.getElementById('signup-station').value.trim(),
      email: document.getElementById('signup-email').value.trim(),
      password: document.getElementById('signup-password').value,
    });
    // signUp() already awaited the fl_profiles insert, so the profile is
    // guaranteed to exist now — drive the transition to the dashboard
    // directly rather than leaving it to whatever onAuthStateChange's
    // SIGNED_IN handler already did (which can race ahead of that insert
    // — see the signupInFlight comment above).
    await handleSession(session);
  } catch (err) {
    signupError.textContent = err.message ?? 'Could not sign up.';
    signupError.classList.remove('hidden');
  } finally {
    signupInFlight = false;
    submitBtn.disabled = false;
  }
});

document.getElementById('logout-btn').addEventListener('click', () => signOut());

async function handleSession(session) {
  if (!session) {
    if (appStarted) stopApp();
    appStarted = false;
    currentProfile = null;
    authScreen.classList.remove('hidden');
    appEl.classList.add('hidden');
    return;
  }
  let profile = await getProfile(session.user.id);
  if (!profile && signupInFlight) {
    // The signup form's own submit handler awaits fl_profiles' insert
    // before calling handleSession() itself, authoritatively, once it's
    // guaranteed to exist — this earlier, auto-fired check (from
    // onAuthStateChange) raced ahead of that insert and found nothing.
    // Back off silently rather than showing a false "no profile" error;
    // the signup handler's own call will settle the real state shortly.
    return;
  }
  // Retry briefly before concluding there's genuinely no profile — mainly
  // a safety net for any OTHER path that can land here with a session
  // whose profile insert hasn't been confirmed yet.
  for (let attempt = 0; !profile && attempt < 5; attempt++) {
    await new Promise((resolve) => setTimeout(resolve, 400));
    profile = await getProfile(session.user.id);
  }
  if (!profile) {
    // Signed in but no fl_profiles row after retrying (e.g. signup's
    // insert genuinely failed partway) — keep them on the auth screen
    // rather than showing a broken dashboard. Write the error into
    // whichever form is actually visible right now — signupError was
    // dead code for this path before (always wrote to loginError, which
    // is invisible while the signup tab is active).
    authScreen.classList.remove('hidden');
    appEl.classList.add('hidden');
    const errorEl = signupForm.classList.contains('hidden') ? loginError : signupError;
    errorEl.textContent = 'Signed in but no officer profile found — contact an admin.';
    errorEl.classList.remove('hidden');
    return;
  }
  currentProfile = profile;
  authScreen.classList.add('hidden');
  appEl.classList.remove('hidden');
  document.getElementById('officer-name').textContent = `${profile.full_name}${profile.station ? ' · ' + profile.station : ''}`;
  if (!appStarted) {
    appStarted = true;
    startApp();
  }
}

getSession().then(handleSession);
onAuthStateChange(handleSession);

// ─────────────────────────────────────────────────────────────────────────
// Dashboard app — (re-)initialized on every successful auth; stopApp()
// above tears it down cleanly on sign-out so a logout->login cycle in the
// same tab works correctly instead of erroring or leaking background work.
// ─────────────────────────────────────────────────────────────────────────

function startApp() {
  // minZoom 4 keeps the view at India-scale or tighter no matter what.
  // Without it, a single bad incident coordinate (an emulator's default
  // Mountain View fix, say) drags fitBounds() below into framing half the
  // globe, and the dashboard opens on a world map.
  const map = L.map('map', { zoomControl: true, minZoom: 4 }).setView([20.5937, 78.9629], 5);
  activeMap = map;

  // #map is sized by its flex parent, not a fixed size, so Leaflet's
  // one-time container measurement at L.map() init can go stale - a late
  // web-font swap or any other post-init reflow leaves the map computing
  // tile positions against the wrong container size (looks "zoomed out to
  // the whole world" even though setView above is correct). Re-measure on
  // every actual size change instead of trusting the initial snapshot.
  const mapEl = document.getElementById('map');
  if (mapEl && 'ResizeObserver' in window) {
    new ResizeObserver(() => map.invalidateSize()).observe(mapEl);
  }
  requestAnimationFrame(() => map.invalidateSize());

  L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
    attribution: '&copy; OpenStreetMap contributors',
    maxZoom: 19,
  }).addTo(map);

  const markersLayer = L.layerGroup().addTo(map);
  const safePointsLayer = L.layerGroup().addTo(map);
  const exceptionsLayer = L.layerGroup().addTo(map);

  let latestIncidents = [];
  let latestZones = [];
  let latestCheckins = [];
  let latestExceptions = [];
  let mapFitted = false;
  let placementMode = null;
  // Cards are re-rendered from scratch on every poll/realtime refresh (full
  // innerHTML replacement, no diffing) — animating on every render would
  // make already-visible cards flash/restart on each ~25s poll. Only the
  // very first render after login gets the stagger-in; live updates after
  // that render instantly. Resets naturally next login since startApp()
  // re-runs fresh (see stopApp()/handleSession()).
  let firstIncidentRender = true;

  function fixQuality(accuracyM) {
    if (accuracyM == null) return 'unknown';
    return accuracyM <= 50 ? 'GPS-quality fix' : 'coarse, network-based fix';
  }

  // Layer-1.5 check-in status (fl_incident_checkins) — bulk-fetched
  // alongside incidents, matched here rather than per-card queried.
  function checkinSummary(inc) {
    if (!inc.checkin_requested_at) return null;
    const total = inc.member_device_ids?.length ?? 0;
    const responses = latestCheckins.filter((c) => c.incident_id === inc.id);
    const safe = responses.filter((c) => c.response === 'safe').length;
    const help = responses.filter((c) => c.response === 'help').length;
    return { total, safe, help, responded: responses.length };
  }

  function markerColor(incident) {
    if (incident.source === 'sos') return COLORS.sos;
    if (incident.source === 'bystander') return COLORS.bystander;
    return incident.confidence === 'low' ? COLORS.clusterLow : COLORS.cluster;
  }

  function renderMap(incidents, safePoints) {
    markersLayer.clearLayers();
    safePointsLayer.clearLayers();
    exceptionsLayer.clearLayers();

    for (const ex of latestExceptions) {
      L.circle([ex.lat, ex.lng], {
        radius: ex.radius_m,
        color: '#fdc500',
        weight: 1,
        fillColor: '#fdc500',
        fillOpacity: 0.08,
      })
        .addTo(exceptionsLayer)
        .bindPopup(
          `<b>🏨 ${escapeHtml(ex.label)}</b><br>${escapeHtml(ex.zone)} &middot; ${ex.radius_m}m radius<br>` +
            `<i>Clusters here always require a check-in confirmation instead of auto-escalating.</i><br>` +
            `<button type="button" class="exception-delete safe-point-delete" data-id="${ex.id}">Remove</button>`
        );
    }

    const withCoords = incidents.filter((i) => i.lat != null && i.lng != null);

    for (const inc of withCoords) {
      const color = markerColor(inc);
      const pulse = inc.escalation_level > 0;
      const icon = L.divIcon({
        className: '',
        html: `<div class="device-dot${pulse ? ' cluster-flagged' : ''}" style="width:14px;height:14px;background:${color};--pulse-color:${color}"></div>`,
        iconSize: [14, 14],
        iconAnchor: [7, 7],
      });
      L.marker([inc.lat, inc.lng], { icon })
        .addTo(markersLayer)
        .bindPopup(popupHtml(inc));
    }

    for (const p of safePoints) {
      const icon = L.divIcon({
        className: '',
        html: `<div class="safe-point-pin safe-point-${p.type}">${SAFE_POINT_ICONS[p.type]}</div>`,
        iconSize: [26, 26],
        iconAnchor: [13, 13],
      });
      L.marker([p.lat, p.lng], { icon })
        .addTo(safePointsLayer)
        .bindPopup(
          `<b>${escapeHtml(p.name)}</b><br>${SAFE_POINT_LABEL[p.type]}${p.capacity ? ` &middot; capacity ${p.capacity}` : ''}<br>` +
            `<button type="button" class="safe-point-delete" data-id="${p.id}">Remove</button>`
        );
    }

    if (!mapFitted && withCoords.length) {
      // maxZoom stops a single tight cluster from slamming the view to
      // street level and losing all regional context.
      map.fitBounds(L.latLngBounds(withCoords.map((i) => [i.lat, i.lng])).pad(0.2), { maxZoom: 11 });
      mapFitted = true;
    }
  }

  function popupHtml(inc) {
    // inc.zone is attacker-reachable free text (any anonymous session can
    // set it via fl_report_incident's p_zone param) — must be escaped, not
    // interpolated raw, or a malicious "victim" report becomes stored XSS
    // against every officer viewing this popup.
    return `<b>${SOURCE_LABEL[inc.source]}</b>${inc.confidence === 'low' ? ' <i>(low confidence)</i>' : ''}<br>` +
      `${escapeHtml(inc.zone ?? '')}<br>${inc.lat.toFixed(5)}, ${inc.lng.toFixed(5)}<br>` +
      `±${Math.round(inc.accuracy_m ?? 0)}m (${fixQuality(inc.accuracy_m)})<br>` +
      `<b>${STATUS_LABEL[inc.status]}</b>` +
      (inc.escalation_level > 0 ? `<br><b style="color:#e2603f">escalated x${inc.escalation_level}</b>` : '') +
      (inc.transport === 'mesh' && inc.hop_count != null ? `<br>via mesh relay, ${inc.hop_count} hop${inc.hop_count === 1 ? '' : 's'}` : '') +
      (inc.cancel_requested_at && inc.status !== 'cancelled'
        ? `<br><b style="color:#d6489a">victim attempted to cancel at ${new Date(inc.cancel_requested_at).toLocaleTimeString()}</b>`
        : '') +
      (checkinSummary(inc)
        ? `<br><i>check-in: ${checkinSummary(inc).responded}/${checkinSummary(inc).total} responded` +
          (checkinSummary(inc).help > 0 ? ` — <b style="color:#d6489a">${checkinSummary(inc).help} need help</b>` : '') +
          `</i>`
        : '');
  }

  function incidentCardHtml(inc, idx = 0, animate = false) {
    const next = NEXT_ACTION[inc.status];
    const escBadge = inc.escalation_level > 0 ? `<span class="badge-esc">escalated x${inc.escalation_level}</span>` : '';
    const confBadge = inc.confidence === 'low' ? `<span class="badge-low">low confidence</span>` : '';
    const cancelNote = inc.cancel_requested_at && inc.status !== 'cancelled'
      ? `<div class="cancel-note">Victim attempted to cancel at ${new Date(inc.cancel_requested_at).toLocaleTimeString()}</div>`
      : '';
    const meshNote = inc.transport === 'mesh' && inc.hop_count != null
      ? `<div class="detail">via mesh relay &middot; ${inc.hop_count} hop${inc.hop_count === 1 ? '' : 's'}</div>`
      : '';
    const checkin = checkinSummary(inc);
    // LOOPHOLE FIX (2026-09-02, part B): a low-confidence cluster this
    // ambiguous doesn't just sit deprioritized anymore — it's actively
    // waiting on a human confirmation from the affected phones
    // themselves. help>0 is the victim's own "second SOS button" firing.
    const checkinNote = checkin
      ? `<div class="detail${checkin.help > 0 ? ' cancel-note' : ''}">check-in: ${checkin.responded}/${checkin.total} responded` +
        (checkin.help > 0 ? ` — <b>${checkin.help} confirmed NEED HELP</b>` : checkin.safe > 0 ? ` (${checkin.safe} safe so far)` : ' — awaiting response') +
        `</div>`
      : '';
    const coords = inc.lat != null ? `${inc.lat.toFixed(5)}, ${inc.lng.toFixed(5)}` : 'no location yet';
    const cardAnim = animate ? ' card-enter' : '';
    const style = animate ? ` style="--enter-i: ${idx}"` : '';
    return `<div class="cluster-card card-${inc.source}${inc.confidence === 'low' ? ' card-low' : ''}${cardAnim}"${style}>
      <div class="zone">${SOURCE_LABEL[inc.source]} — ${escapeHtml(inc.zone ?? 'unknown zone')} ${escBadge}${confBadge}</div>
      <div class="detail">${coords} &middot; ±${Math.round(inc.accuracy_m ?? 0)}m (${fixQuality(inc.accuracy_m)})</div>
      ${inc.note ? `<div class="note">&ldquo;${escapeHtml(inc.note)}&rdquo;</div>` : ''}
      ${meshNote}
      ${checkinNote}
      ${cancelNote}
      <div class="card-footer">
        <span class="status-pill">${STATUS_LABEL[inc.status]}</span>
        ${next ? `<button type="button" class="advance-btn" data-id="${inc.id}" data-action="${inc.status}">${next.label}</button>` : ''}
      </div>
    </div>`;
  }

  function resolvedCardHtml(inc, idx = 0, animate = false) {
    const cardAnim = animate ? ' card-enter' : '';
    const style = animate ? ` style="--enter-i: ${idx}"` : '';
    return `<div class="cluster-card card-resolved${cardAnim}"${style}>
      <div class="zone">${SOURCE_LABEL[inc.source]} — ${escapeHtml(inc.zone ?? 'unknown zone')}</div>
      <div class="detail">resolved ${new Date(inc.resolved_at).toLocaleTimeString()}</div>
      <div class="card-footer">
        <span class="status-pill">Resolved</span>
        <button type="button" class="reopen-btn" data-id="${inc.id}">Reopen</button>
      </div>
    </div>`;
  }

  function renderSidebar(incidents) {
    const active = incidents
      .filter((i) => !['resolved', 'cancelled'].includes(i.status))
      .sort((a, b) => (b.escalation_level - a.escalation_level) || (new Date(b.reported_at) - new Date(a.reported_at)));

    const twoHoursAgo = Date.now() - 2 * 60 * 60 * 1000;
    const resolved = incidents
      .filter((i) => i.status === 'resolved' && i.resolved_at && new Date(i.resolved_at).getTime() > twoHoursAgo)
      .sort((a, b) => new Date(b.resolved_at) - new Date(a.resolved_at));

    document.getElementById('stat-new').textContent = active.filter((i) => i.status === 'new').length;
    document.getElementById('stat-active').textContent = active.filter((i) => i.status !== 'new').length;
    document.getElementById('stat-escalated').textContent = active.filter((i) => i.escalation_level > 0).length;

    const animate = firstIncidentRender;
    const listEl = document.getElementById('incident-list');
    listEl.innerHTML = active.length
      ? active.map((inc, idx) => incidentCardHtml(inc, idx, animate)).join('')
      : '<p class="empty-state">No active incidents.</p>';

    const resolvedListEl = document.getElementById('resolved-list');
    resolvedListEl.innerHTML = resolved.length
      ? resolved.map((inc, idx) => resolvedCardHtml(inc, idx, animate)).join('')
      : '<p class="empty-state">Nothing resolved in the last 2 hours.</p>';
    document.getElementById('resolved-count').textContent = resolved.length;
    firstIncidentRender = false;
  }

  document.getElementById('incident-list').addEventListener('click', async (e) => {
    const btn = e.target.closest('.advance-btn');
    if (!btn) return;
    const action = NEXT_ACTION[btn.dataset.action];
    if (!action) return;
    btn.disabled = true;
    try {
      await action.fn(btn.dataset.id);
      await loadAndRenderIncidents();
    } catch (err) {
      console.error(err);
      alert('Could not update status — check the console.');
    } finally {
      btn.disabled = false;
    }
  });

  document.getElementById('resolved-list').addEventListener('click', async (e) => {
    const btn = e.target.closest('.reopen-btn');
    if (!btn) return;
    btn.disabled = true;
    try {
      await reopenIncident(btn.dataset.id);
      await loadAndRenderIncidents();
    } catch (err) {
      console.error(err);
      alert('Could not reopen — check the console.');
      btn.disabled = false;
    }
  });

  const resolvedToggle = document.getElementById('resolved-toggle');
  resolvedToggle.addEventListener('click', () => {
    document.getElementById('resolved-list').classList.toggle('hidden');
    resolvedToggle.classList.toggle('open');
  });

  // ── Risk zones ──
  function riskZoneRowHtml(z) {
    // escapeHtml() is safe for the text-node <span> below but NOT for the
    // data-zone="..." attributes — it doesn't escape quotes, so a zone name
    // containing `" onmouseover="...` would break out of the attribute.
    // Use escapeAttr() for those.
    return `<div class="zone-row ${z.active ? 'zone-active' : 'zone-inactive'}">
      <div class="zone-row-main">
        <label class="switch">
          <input type="checkbox" class="zone-toggle" data-zone="${escapeAttr(z.zone)}" ${z.active ? 'checked' : ''} />
          <span class="slider"></span>
        </label>
        <span class="zone-name">${escapeHtml(z.zone)}</span>
      </div>
      <select class="zone-severity" data-zone="${escapeAttr(z.zone)}">
        <option value="watch" ${z.severity === 'watch' ? 'selected' : ''}>watch (needs 5+ devices)</option>
        <option value="warning" ${z.severity === 'warning' ? 'selected' : ''}>warning (needs 4+ devices)</option>
        <option value="severe" ${z.severity === 'severe' ? 'selected' : ''}>severe (needs 3+ devices)</option>
      </select>
    </div>`;
  }

  async function loadAndRenderRiskZones() {
    latestZones = await fetchRiskZones();
    document.getElementById('risk-zone-list').innerHTML = latestZones.length
      ? latestZones.map(riskZoneRowHtml).join('')
      : '<p class="empty-state">No zones declared yet.</p>';
  }

  // ── Building exceptions (LOOPHOLE FIX, 2026-09-02, part B) ──
  // Marking a building here does NOT turn off Layer-1 detection there —
  // every cluster inside the radius always routes through the check-in
  // confirmation instead of auto-escalating straight to high-confidence.
  // See fl_zone_exceptions / fl_detect_stillness_clusters in schema.sql.
  function zoneExceptionRowHtml(e) {
    return `<div class="zone-row">
      <div class="zone-row-main">
        <span class="zone-name">🏨 ${escapeHtml(e.label)}</span>
        <span class="detail">${escapeHtml(e.zone)} &middot; ${e.radius_m}m radius</span>
      </div>
      <button type="button" class="exception-delete safe-point-delete" data-id="${e.id}">Remove</button>
    </div>`;
  }

  async function loadAndRenderZoneExceptions() {
    latestExceptions = await fetchZoneExceptions();
    document.getElementById('zone-exception-list').innerHTML = latestExceptions.length
      ? latestExceptions.map(zoneExceptionRowHtml).join('')
      : '<p class="empty-state">No building exceptions marked yet.</p>';
    renderMap(latestIncidents, latestSafePoints);
  }

  document.getElementById('zone-exception-list').addEventListener('click', async (e) => {
    const btn = e.target.closest('.exception-delete');
    if (!btn) return;
    btn.disabled = true;
    try {
      await deleteZoneException(btn.dataset.id);
      await loadAndRenderZoneExceptions();
    } catch (err) {
      console.error(err);
      alert('Could not remove — check the console.');
      btn.disabled = false;
    }
  });

  document.getElementById('risk-zone-list').addEventListener('change', async (e) => {
    if (e.target.classList.contains('zone-toggle')) {
      try {
        await setZoneActive(e.target.dataset.zone, e.target.checked);
      } catch (err) {
        console.error(err);
        alert('Could not update zone — check the console.');
        e.target.checked = !e.target.checked;
      }
    } else if (e.target.classList.contains('zone-severity')) {
      try {
        await setZoneSeverity(e.target.dataset.zone, e.target.value);
      } catch (err) {
        console.error(err);
        alert('Could not update severity — check the console.');
      }
    }
  });

  document.getElementById('new-zone-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const input = document.getElementById('new-zone-name');
    const name = input.value.trim();
    if (!name) return;
    try {
      await declareZone(name);
      input.value = '';
    } catch (err) {
      console.error(err);
      alert('Could not add zone — check the console (it may already exist).');
    }
  });

  // ── Safe points ──
  const PLACEMENT_LABEL = { ...SAFE_POINT_LABEL, exception: 'building exception' };

  function setPlacementMode(mode) {
    placementMode = mode;
    document.getElementById('add-shelter-btn').classList.toggle('armed', mode === 'shelter');
    document.getElementById('add-hospital-btn').classList.toggle('armed', mode === 'hospital');
    document.getElementById('add-exception-btn').classList.toggle('armed', mode === 'exception');
    document.getElementById('map').classList.toggle('placement-armed', Boolean(mode));
    const hint = document.getElementById('placement-hint');
    if (mode) {
      hint.textContent = `Click the map to place a ${PLACEMENT_LABEL[mode].toLowerCase()} — Esc to cancel.`;
      hint.classList.remove('hidden');
    } else {
      hint.classList.add('hidden');
    }
  }

  document.getElementById('add-shelter-btn').addEventListener('click', () => {
    setPlacementMode(placementMode === 'shelter' ? null : 'shelter');
  });
  document.getElementById('add-hospital-btn').addEventListener('click', () => {
    setPlacementMode(placementMode === 'hospital' ? null : 'hospital');
  });
  document.getElementById('add-exception-btn').addEventListener('click', () => {
    setPlacementMode(placementMode === 'exception' ? null : 'exception');
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && placementMode) setPlacementMode(null);
  });

  function exceptionFormHtml(lat, lng) {
    const zoneOptions = latestZones.map((z) => `<option value="${escapeAttr(z.zone)}">${escapeHtml(z.zone)}</option>`).join('');
    return `
      <form id="exception-form" class="safe-point-form">
        <label>🏨 Building / location name
          <input type="text" id="exception-label" required maxlength="60" placeholder="e.g. Lakeview Hotel" />
        </label>
        <label>Zone
          <select id="exception-zone" required>${zoneOptions}</select>
        </label>
        <label>Radius (metres)
          <input type="number" id="exception-radius" min="10" max="500" value="60" />
        </label>
        <div class="safe-point-form-coords">${lat.toFixed(5)}, ${lng.toFixed(5)}</div>
        <div class="safe-point-form-actions">
          <button type="button" id="safe-point-cancel">Cancel</button>
          <button type="submit">Save</button>
        </div>
      </form>`;
  }

  function safePointFormHtml(type, lat, lng) {
    return `
      <form id="safe-point-form" class="safe-point-form">
        <label>${SAFE_POINT_ICONS[type]} ${SAFE_POINT_LABEL[type]} name
          <input type="text" id="safe-point-name" required maxlength="60" />
        </label>
        ${type === 'shelter' ? '<label>Capacity (optional)<input type="number" id="safe-point-capacity" min="0" /></label>' : ''}
        <div class="safe-point-form-coords">${lat.toFixed(5)}, ${lng.toFixed(5)}</div>
        <div class="safe-point-form-actions">
          <button type="button" id="safe-point-cancel">Cancel</button>
          <button type="submit">Save</button>
        </div>
      </form>`;
  }

  map.on('click', (event) => {
    if (!placementMode) return;
    const type = placementMode;
    const { lat, lng } = event.latlng;

    if (type === 'exception') {
      if (!latestZones.length) {
        alert('Declare a risk zone first — a building exception belongs to one.');
        setPlacementMode(null);
        return;
      }
      L.popup({ closeOnClick: false, autoClose: true, className: 'safe-point-popup' })
        .setLatLng(event.latlng)
        .setContent(exceptionFormHtml(lat, lng))
        .openOn(map);

      document.getElementById('safe-point-cancel').addEventListener('click', () => map.closePopup());
      document.getElementById('exception-form').addEventListener('submit', async (submitEvent) => {
        submitEvent.preventDefault();
        const label = document.getElementById('exception-label').value.trim();
        const zone = document.getElementById('exception-zone').value;
        const radiusM = Number(document.getElementById('exception-radius').value) || 60;
        if (!label || !zone) return;
        try {
          await addZoneException({ zone, label, lat, lng, radiusM });
          map.closePopup();
          setPlacementMode(null);
          await loadAndRenderZoneExceptions();
        } catch (err) {
          console.error(err);
          alert('Could not save — check the console.');
        }
      });
      return;
    }

    L.popup({ closeOnClick: false, autoClose: true, className: 'safe-point-popup' })
      .setLatLng(event.latlng)
      .setContent(safePointFormHtml(type, lat, lng))
      .openOn(map);

    const form = document.getElementById('safe-point-form');
    document.getElementById('safe-point-cancel').addEventListener('click', () => map.closePopup());
    form.addEventListener('submit', async (submitEvent) => {
      submitEvent.preventDefault();
      const name = document.getElementById('safe-point-name').value.trim();
      if (!name) return;
      const capacityEl = document.getElementById('safe-point-capacity');
      const capacity = capacityEl && capacityEl.value ? Number(capacityEl.value) : null;
      try {
        await addSafePoint({ type, name, lat, lng, capacity });
        map.closePopup();
        setPlacementMode(null);
        await loadAndRenderSafePoints();
      } catch (err) {
        console.error(err);
        alert('Could not save — check the console.');
      }
    });
  });

  map.on('popupopen', (event) => {
    const el = event.popup.getElement();
    const safePointBtn = el?.querySelector('.safe-point-delete');
    if (safePointBtn) {
      safePointBtn.addEventListener('click', async () => {
        safePointBtn.disabled = true;
        try {
          await deleteSafePoint(safePointBtn.dataset.id);
          await loadAndRenderSafePoints();
        } catch (err) {
          console.error(err);
          alert('Could not remove — check the console.');
        }
      });
    }
    const exceptionBtn = el?.querySelector('.exception-delete');
    if (exceptionBtn) {
      exceptionBtn.addEventListener('click', async () => {
        exceptionBtn.disabled = true;
        try {
          await deleteZoneException(exceptionBtn.dataset.id);
          await loadAndRenderZoneExceptions();
        } catch (err) {
          console.error(err);
          alert('Could not remove — check the console.');
        }
      });
    }
  });

  let latestSafePoints = [];
  async function loadAndRenderSafePoints() {
    latestSafePoints = await fetchSafePoints();
    renderMap(latestIncidents, latestSafePoints);
  }

  // loadAndRenderIncidents() is called from several independent triggers
  // (a status-action click, the realtime subscription, the ~25s
  // background poll) that can overlap — confirmed via E2E testing: a
  // slower in-flight fetch issued BEFORE a status change can still
  // resolve AFTER a faster one issued right after that change, silently
  // clobbering the fresh render back to stale data (e.g. "Mark resolved"
  // appearing to un-resolve itself for a moment). Guard by sequence
  // number so only the most-recently-ISSUED fetch's result ever renders.
  let incidentsFetchSeq = 0;
  async function loadAndRenderIncidents() {
    const seq = ++incidentsFetchSeq;
    const [incidents, checkins] = await Promise.all([fetchIncidents(), fetchIncidentCheckins()]);
    if (seq !== incidentsFetchSeq) return; // a newer fetch has since started — ours is stale
    notifyIncidentChanges(latestIncidents, incidents);
    latestIncidents = incidents;
    latestCheckins = checkins;
    renderSidebar(latestIncidents);
    renderMap(latestIncidents, latestSafePoints);
  }

  // Diffs against the previous fetch (not the raw realtime payload — this
  // runs from the ~25s poll and status-action refreshes too, so it has to
  // work from a full-list comparison either way) and toasts only what an
  // officer would actually want a nudge for: a brand-new active incident, or
  // an existing one escalating further. Skips the very first call after
  // login (previous === []) so the ~30 seeded/pre-existing rows don't all
  // toast at once, and skips status transitions like acknowledge/dispatch/
  // resolve since those are the officer's own actions, not new information.
  function notifyIncidentChanges(previous, next) {
    if (!previous.length) return;
    const prevById = new Map(previous.map((i) => [i.id, i]));
    for (const inc of next) {
      const before = prevById.get(inc.id);
      const zone = escapeHtml(inc.zone || 'unknown zone');
      if (!before) {
        if (inc.status === 'resolved' || inc.status === 'cancelled') continue;
        if (inc.source === 'cluster') showToast(`New distress cluster in ${zone}`, 'cluster');
        else if (inc.source === 'sos') showToast(`New SOS in ${zone}`, 'sos');
        else showToast(`New bystander report in ${zone}`, 'bystander');
      } else if (inc.escalation_level > before.escalation_level) {
        showToast(`Escalated ×${inc.escalation_level} in ${zone}`, 'escalated');
      }
    }
  }

  loadAndRenderIncidents();
  loadAndRenderSafePoints();
  loadAndRenderRiskZones();
  loadAndRenderZoneExceptions();

  activeChannels.push(subscribeIncidents(() => loadAndRenderIncidents()));
  activeChannels.push(subscribeIncidentCheckins(() => loadAndRenderIncidents()));
  activeChannels.push(subscribeSafePoints(() => loadAndRenderSafePoints()));
  activeChannels.push(subscribeRiskZones(() => loadAndRenderRiskZones()));
  activeChannels.push(subscribeZoneExceptions(() => loadAndRenderZoneExceptions()));
  activePollId = startBackgroundPolling(() => loadAndRenderIncidents());
}
