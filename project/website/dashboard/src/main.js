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
  proposeResolution,
  forceResolve,
  startBackgroundPolling,
  subscribeIncidents,
  subscribeIncidentCheckins,
} from './incidents.js';
import { setZoneActive, setZoneSeverity, declareZone, subscribeRiskZones, fetchRiskZones } from './riskZones.js';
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
import {
  fetchHazardZones,
  setZoneGeometry,
  setZoneWindow,
  fetchOpenIncidentHazards,
  fetchGhostDeviceCount,
  archiveGhostDevices,
} from './hazards.js';
import { fetchCommunityShelters, subscribeCommunityShelters } from './communityShelters.js';
import { geoJsonOuterRings, ringToGeoJsonPolygon } from './geo.js';
import {
  fetchZoneGaugeStatus,
  fetchGaugeCatalog,
  addZoneGauge,
  removeZoneGauge,
  subscribeGaugeReadings,
} from './gauges.js';

const COLORS = {
  sos: '#d6489a',
  bystander: '#5b8def',
  cluster: '#e2603f',
  clusterLow: '#8a5a4a',
};

const SOURCE_LABEL = { sos: 'SOS', bystander: 'Bystander report', cluster: 'Distress cluster' };
const STATUS_LABEL = { new: 'New', acknowledged: 'Acknowledged', dispatched: 'Team dispatched', resolve_pending: 'Awaiting victim confirmation', resolved: 'Resolved', cancelled: 'Cancelled' };
// The linear officer flow. 'dispatched' now PROPOSES a resolution rather than
// closing it outright — the incident only registers as resolved once the
// victim confirms they are safe (see resolve_pending handling below).
const NEXT_ACTION = {
  new: { label: 'Acknowledge', fn: acknowledgeIncident },
  acknowledged: { label: 'Dispatch team', fn: dispatchIncident },
  dispatched: { label: 'Mark resolved', fn: proposeResolution },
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
  // Hazard footprints sit UNDER the incident markers — they're context for
  // reading the dots, never something that should cover one up.
  const hazardLayer = L.layerGroup().addTo(map);
  const communityLayer = L.layerGroup().addTo(map);
  const draftLayer = L.layerGroup().addTo(map);
  hazardLayer.setZIndex?.(200);

  let latestIncidents = [];
  let latestZones = [];
  let latestHazards = [];
  let latestCheckins = [];
  let latestExceptions = [];
  let latestCommunityShelters = [];
  let incidentHazards = new Map();
  // While drawing a zone footprint: { zone, points: [[lat,lng], ...] }.
  let hazardDraft = null;
  let latestGaugeStatus = [];
  let gaugeCatalog = [];
  let mapFitted = false;
  let placementMode = null;
  // Cards are re-rendered from scratch on every poll/realtime refresh (full
  // innerHTML replacement, no diffing) — animating on every render would
  // make already-visible cards flash/restart on each ~25s poll. Only the
  // very first render after login gets the stagger-in; live updates after
  // that render instantly. Resets naturally next login since startApp()
  // re-runs fresh (see stopApp()/handleSession()).
  let firstIncidentRender = true;

  const HAZARD_COLORS = { severe: '#ef5b5b', warning: '#e2934a', watch: '#e2c24a' };

  function fixQuality(accuracyM) {
    if (accuracyM == null) return 'unknown';
    return accuracyM <= 50 ? 'GPS-quality fix' : 'coarse, network-based fix';
  }

  // Layer-1.5 check-in status (fl_incident_checkins) — bulk-fetched
  // alongside incidents, matched here rather than per-card queried.
  // How long the incident has been open. This is the number an officer
  // actually triages on — "waiting 14 minutes" drives a decision in a way
  // that a pair of coordinates never does, and until now the card showed
  // the coordinates and not this.
  function timeAgo(iso) {
    if (!iso) return null;
    const secs = Math.max(0, Math.floor((Date.now() - new Date(iso).getTime()) / 1000));
    if (secs < 60) return `${secs}s`;
    const mins = Math.floor(secs / 60);
    if (mins < 60) return `${mins}m`;
    const hrs = Math.floor(mins / 60);
    if (hrs < 24) return `${hrs}h ${mins % 60}m`;
    return `${Math.floor(hrs / 24)}d ${hrs % 24}h`;
  }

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
    hazardLayer.clearLayers();
    communityLayer.clearLayers();

    // Drawn flood footprints. A zone that is armed but outside its own
    // time window is drawn dashed and faint rather than hidden — an
    // officer needs to see that the area exists and is simply not in its
    // hot hours, not wonder where it went.
    for (const zone of latestHazards) {
      const rings = geoJsonOuterRings(zone.geojson);
      if (!rings.length) continue;
      const color = HAZARD_COLORS[zone.severity] ?? HAZARD_COLORS.watch;
      const hot = zone.hazard_now;
      for (const ring of rings) {
        L.polygon(ring, {
          color,
          weight: hot ? 2 : 1,
          opacity: hot ? 0.95 : 0.5,
          dashArray: hot ? null : '5,6',
          fillColor: color,
          fillOpacity: hot ? 0.14 : 0.05,
        })
          .addTo(hazardLayer)
          .bindPopup(
            `<b>${escapeHtml(zone.zone)}</b><br>${escapeHtml(zone.severity)} &middot; ` +
              `${hot ? '<b style="color:#ef5b5b">hazard active now</b>' : 'outside its active window'}` +
              (zone.window_start_ist
                ? `<br>window ${escapeHtml(String(zone.window_start_ist))}–${escapeHtml(String(zone.window_end_ist))} IST`
                : '')
          );
      }
    }

    // Residents' own homes. Officers see the real position (they are
    // coordinating a response); victims only ever get an obscured one
    // until the owner accepts them — that split is enforced server-side
    // in fl_nearby_shelters, not here.
    for (const shelter of latestCommunityShelters) {
      const icon = L.divIcon({
        className: '',
        html: `<div class="safe-point-pin safe-point-community${shelter.status === 'busy' ? ' community-busy' : ''}">🏠</div>`,
        iconSize: [26, 26],
        iconAnchor: [13, 13],
      });
      L.marker([shelter.lat, shelter.lng], { icon })
        .addTo(communityLayer)
        .bindPopup(
          `<b>${escapeHtml(shelter.label)}</b><br>resident-offered shelter &middot; ${escapeHtml(shelter.status)}` +
            (shelter.capacity ? `<br>capacity ${shelter.capacity}` : '') +
            (shelter.contact_note ? `<br>${escapeHtml(shelter.contact_note)}` : '')
        );
    }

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
    const hazard = incidentHazards.get(inc.id);
    return `<b>${SOURCE_LABEL[inc.source]}</b>${inc.confidence === 'low' ? ' <i>(low confidence)</i>' : ''}<br>` +
      (hazard ? `<b style="color:#ef5b5b">inside an active ${escapeHtml(hazard.severity)} hazard area</b><br>` : '') +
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
    // Inside a drawn, currently-active flood footprint — the whole point
    // of the hazard overlay is that this incident outranks an identical
    // one on dry ground.
    const hazard = incidentHazards.get(inc.id);
    const hazardBadge = hazard ? `<span class="badge-hazard">in ${escapeHtml(hazard.severity)} hazard area</span>` : '';
    // A cluster big enough to look like an ordinary crowd. It is NOT
    // suppressed (a flooded apartment block looks exactly like a bus
    // stand from device signals alone) — it is routed through the same
    // check-in gate a marked building uses, and labelled so an officer
    // reads it as ambiguous rather than weak.
    const densityNote = inc.density_flagged
      ? `<div class="detail">crowd-sized group (${inc.member_device_ids?.length ?? 0} devices) &middot; verifying by check-in before dispatch</div>`
      : '';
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
    // Reverse-geocoded once at write time and stored, so it is still here
    // when the geocoder isn't (see 2026-09-09_incident-address.sql). The
    // coordinates line below is kept, not replaced: an address is what a
    // responder navigates by, the coordinates and their error radius are
    // what they judge precision by, and dropping either makes the card
    // worse. Null address simply omits the line — never a blank or a
    // "resolving..." placeholder that would age badly on screen.
    const addressLine = inc.address
      ? `<div class="detail detail-address">${escapeHtml(inc.address)}</div>`
      : '';
    const age = timeAgo(inc.reported_at);
    const cardAnim = animate ? ' card-enter' : '';
    const style = animate ? ` style="--enter-i: ${idx}"` : '';
    return `<div class="cluster-card card-${inc.source}${inc.confidence === 'low' ? ' card-low' : ''}${cardAnim}"${style}>
      <div class="zone">${SOURCE_LABEL[inc.source]} — ${escapeHtml(inc.zone ?? 'unknown zone')} ${escBadge}${confBadge}${hazardBadge}</div>
      ${age ? `<div class="card-age${inc.escalation_level > 0 ? ' card-age-urgent' : ''}"><span class="age-n">${age}</span><span class="age-l">open · ${STATUS_LABEL[inc.status]}</span></div>` : ''}
      ${addressLine}
      <div class="detail detail-coords">${coords} &middot; ±${Math.round(inc.accuracy_m ?? 0)}m (${fixQuality(inc.accuracy_m)})</div>
      ${inc.note ? `<div class="note">&ldquo;${escapeHtml(inc.note)}&rdquo;</div>` : ''}
      ${meshNote}
      ${densityNote}
      ${checkinNote}
      ${cancelNote}
      <div class="card-footer">
        <span class="status-pill${inc.status === 'resolve_pending' ? ' status-pill-pending' : ''}">${STATUS_LABEL[inc.status]}</span>
        ${
          inc.status === 'resolve_pending'
            ? `<button type="button" class="force-resolve-btn" data-id="${inc.id}">Victim unreachable — close anyway</button>`
            : next
              ? `<button type="button" class="advance-btn" data-id="${inc.id}" data-action="${inc.status}">${next.label}</button>`
              : ''
        }
      </div>
      ${inc.status === 'resolve_pending' ? '<div class="detail pending-note">Resolution proposed — waiting for the victim to confirm they are safe. If they report still in danger, this returns to dispatched.</div>' : ''}
    </div>`;
  }

  function resolvedCardHtml(inc, idx = 0, animate = false) {
    const cardAnim = animate ? ' card-enter' : '';
    const style = animate ? ` style="--enter-i: ${idx}"` : '';
    const confirmedBadge =
      inc.victim_response === 'safe'
        ? '<span class="badge-confirmed">victim confirmed safe</span>'
        : '<span class="badge-manual">closed by officer</span>';
    return `<div class="cluster-card card-resolved${cardAnim}"${style}>
      <div class="zone">${SOURCE_LABEL[inc.source]} — ${escapeHtml(inc.zone ?? 'unknown zone')} ${confirmedBadge}</div>
      <div class="detail">resolved ${new Date(inc.resolved_at).toLocaleTimeString()}</div>
      <div class="card-footer">
        <span class="status-pill">Resolved</span>
        <button type="button" class="reopen-btn" data-id="${inc.id}">Reopen</button>
      </div>
    </div>`;
  }

  function renderSidebar(incidents) {
    // Ordering: escalation first (unchanged), then whether the incident
    // sits inside an active hazard footprint — that is exactly the
    // "prioritise residents in active hazard zones over other callers"
    // the overlay exists for — then most recent.
    const inHazard = (i) => (incidentHazards.has(i.id) ? 1 : 0);
    const active = incidents
      .filter((i) => !['resolved', 'cancelled'].includes(i.status))
      .sort(
        (a, b) =>
          b.escalation_level - a.escalation_level ||
          inHazard(b) - inHazard(a) ||
          new Date(b.reported_at) - new Date(a.reported_at)
      );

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
    const forceBtn = e.target.closest('.force-resolve-btn');
    if (forceBtn) {
      if (!confirm('Close this incident WITHOUT the victim confirming they are safe? Use this only when the victim is genuinely unreachable (dead/submerged phone).')) return;
      forceBtn.disabled = true;
      try {
        await forceResolve(forceBtn.dataset.id);
        await loadAndRenderIncidents();
      } catch (err) {
        console.error(err);
        alert('Could not close — check the console.');
        forceBtn.disabled = false;
      }
      return;
    }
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
    const hasFootprint = Boolean(z.geojson);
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
      ${gaugeBlockHtml(z)}
      <div class="zone-hazard-row">
        <button type="button" class="zone-draw" data-zone="${escapeAttr(z.zone)}">${hasFootprint ? 'Redraw' : 'Draw'} footprint</button>
        ${hasFootprint ? `<button type="button" class="zone-clear" data-zone="${escapeAttr(z.zone)}">Remove footprint</button>` : ''}
        ${hasFootprint && z.hazard_now ? '<span class="badge-hazard">hazard live</span>' : ''}
        <label class="zone-window">
          <span class="zone-window-label">Active hours <span class="zone-window-hint">— blank = 24/7</span></span>
          <input type="time" class="zone-window-start" data-zone="${escapeAttr(z.zone)}" value="${timeValue(z.window_start_ist)}" />
          <span>–</span>
          <input type="time" class="zone-window-end" data-zone="${escapeAttr(z.zone)}" value="${timeValue(z.window_end_ist)}" />
          <span>IST</span>
        </label>
      </div>
    </div>`;
  }

  // '23:00:00' -> '23:00' for <input type="time">; blank means "always".
  function timeValue(t) {
    return t ? String(t).slice(0, 5) : '';
  }

  // ── CWC river gauges ──
  // A ward mapped to a gauge arms itself from live Central Water
  // Commission data, so stillness detection stands by until water is
  // actually rising rather than waiting for someone to remember. The
  // machine may only ever stand down what it armed itself — an officer's
  // switch is never undone automatically, which is why provenance is
  // shown here rather than hidden.
  function gaugeBlockHtml(z) {
    const rows = latestGaugeStatus.filter((g) => g.zone === z.zone);
    const provenance =
      z.active && z.armed_source === 'gauge'
        ? '<span class="badge-gauge">armed by CWC gauge</span>'
        : z.active
          ? '<span class="badge-manual">armed by officer</span>'
          : '';

    const gaugeLines = rows.length
      ? rows
          .map((g) => {
            const status = g.status ?? 'no reading yet';
            const cls =
              g.status === 'DANGER' || g.status === 'EXTREME'
                ? 'gauge-danger'
                : g.status === 'WARNING'
                  ? 'gauge-warning'
                  : 'gauge-normal';
            const label = g.gauge_name ? `${g.gauge_name} (${g.station_code})` : g.station_code;
            const seen = g.observed_at ? new Date(g.observed_at).toLocaleTimeString() : 'never';
            return `<div class="gauge-line">
              <span class="gauge-dot ${g.stale ? 'gauge-stale' : cls}"></span>
              <span class="gauge-name">${escapeHtml(label)}</span>
              <span class="detail">${escapeHtml(String(status))}${
              g.trend && g.trend !== 'UNKNOWN' ? ` &middot; ${escapeHtml(g.trend.toLowerCase())}` : ''
            }${g.value != null ? ` &middot; ${g.value} m` : ''} &middot; arms at ${escapeHtml(g.arm_on)}</span>
              <span class="detail">${g.stale ? 'stale — ignored' : `seen ${seen}`}</span>
              <button type="button" class="gauge-remove" data-zone="${escapeAttr(g.zone)}" data-station="${escapeAttr(
                g.station_code
              )}">×</button>
            </div>`;
          })
          .join('')
      : '<div class="detail">No river gauge mapped — this ward is armed by hand only.</div>';

    const options = gaugeCatalog
      .map(
        (g) =>
          `<option value="${escapeAttr(g.station_code)}">${escapeHtml(
            g.name ? `${g.name} (${g.station_code})` : g.station_code
          )}</option>`
      )
      .join('');

    return `<div class="zone-gauges">
      <div class="zone-gauges-head">CWC river gauges ${provenance}</div>
      ${gaugeLines}
      <div class="gauge-add">
        <select class="gauge-select" data-zone="${escapeAttr(z.zone)}">
          <option value="">Add a gauge…</option>${options}
        </select>
        <select class="gauge-armon" data-zone="${escapeAttr(z.zone)}">
          <option value="WARNING">arm at warning</option>
          <option value="DANGER">arm at danger</option>
        </select>
        <button type="button" class="gauge-add-btn" data-zone="${escapeAttr(z.zone)}">Add</button>
      </div>
    </div>`;
  }

  async function loadGauges() {
    [latestGaugeStatus, gaugeCatalog] = await Promise.all([fetchZoneGaugeStatus(), fetchGaugeCatalog()]);
  }

  // ── Arming strip (Live panel) ──
  // The gauge block in Setup answers "which river governs this ward and
  // what is it doing". This answers the only question an officer has
  // mid-incident: is anything watching, and did a machine or a person
  // decide that. Read-only on purpose — arming controls stay in Setup so
  // nothing here can be fat-fingered during a response.
  function renderArmingStrip() {
    const el = document.getElementById('arming-strip');
    if (!el) return;

    const armed = latestZones.filter((z) => z.active);
    const byGauge = armed.filter((z) => z.armed_source === 'gauge');

    if (!armed.length) {
      el.innerHTML =
        '<span class="arming-dot arming-dot-idle"></span>' +
        '<span class="arming-main">No ward armed — Layer 1 standing by</span>' +
        '<span class="arming-detail">Stillness detection only runs inside an armed ward.</span>';
      return;
    }

    // The worst live reading across every mapped gauge, ignoring stale
    // ones — a stale gauge is being ignored by the arming logic too, so
    // showing it here would overstate what the system is acting on.
    const RANK = { EXTREME: 4, DANGER: 3, WARNING: 2 };
    const worst = latestGaugeStatus
      .filter((g) => !g.stale && RANK[g.status])
      .sort((a, b) => RANK[b.status] - RANK[a.status] || (b.value ?? 0) - (a.value ?? 0))[0];

    const detail = worst
      ? `${escapeHtml(worst.gauge_name || worst.station_code)} ${escapeHtml(worst.status)}` +
        `${worst.value != null ? ` &middot; ${worst.value} m` : ''}` +
        `${worst.observed_at ? ` &middot; seen ${new Date(worst.observed_at).toLocaleTimeString()}` : ''}`
      : 'No live river gauge reading — armed by officer.';

    const dotCls = byGauge.length ? 'arming-dot-gauge' : 'arming-dot-officer';
    const main =
      `${armed.length} ward${armed.length === 1 ? '' : 's'} armed` +
      (byGauge.length ? ` &middot; ${byGauge.length} by CWC gauge` : ' &middot; by officer');

    el.innerHTML =
      `<span class="arming-dot ${dotCls}"></span>` +
      `<span class="arming-main">${main}</span>` +
      `<span class="arming-detail">${detail}</span>`;
  }

  async function loadAndRenderRiskZones() {
    // fl_hazard_zones() returns everything the plain zone list did, plus
    // the drawn footprint and whether it is hot right now — one source of
    // truth for the sidebar and the map overlay both.
    // fl_hazard_zones() does NOT carry armed_source/auto_armed_at, so merge
    // those from fl_risk_zones — otherwise the "armed by CWC gauge" vs "armed
    // by officer" badge is always wrong (it fell through to "officer" for a
    // gauge-armed ward like Zone D).
    const [hazards, , zoneMeta] = await Promise.all([fetchHazardZones(), loadGauges(), fetchRiskZones()]);
    const zoneMetaByName = new Map((zoneMeta || []).map((z) => [z.zone, z]));
    latestHazards = hazards.map((z) => {
      const m = zoneMetaByName.get(z.zone);
      return m ? { ...z, armed_source: m.armed_source, auto_armed_at: m.auto_armed_at } : z;
    });
    latestZones = latestHazards;
    document.getElementById('risk-zone-list').innerHTML = latestZones.length
      ? latestZones.map(riskZoneRowHtml).join('')
      : '<p class="empty-state">No zones declared yet.</p>';
    renderArmingStrip();
    renderMap(latestIncidents, latestSafePoints);
  }

  // ── Drawing a hazard footprint ──
  // Hand-rolled rather than pulling in Leaflet.draw: this needs exactly
  // one gesture (click corners, save), and the CSP-free dependency budget
  // on a deadline is better spent elsewhere.
  function startHazardDraft(zone) {
    setPlacementMode(null);
    hazardDraft = { zone, points: [] };
    renderHazardDraft();
  }

  function cancelHazardDraft() {
    hazardDraft = null;
    renderHazardDraft();
  }

  function renderHazardDraft() {
    draftLayer.clearLayers();
    const hint = document.getElementById('placement-hint');
    const mapEl = document.getElementById('map');

    if (!hazardDraft) {
      mapEl.classList.remove('placement-armed');
      hint.classList.add('hidden');
      hint.innerHTML = '';
      return;
    }

    mapEl.classList.add('placement-armed');
    const pts = hazardDraft.points;
    if (pts.length >= 3) {
      L.polygon(pts, { color: '#7c5cff', weight: 2, fillOpacity: 0.12, dashArray: '4,4' }).addTo(draftLayer);
    } else if (pts.length === 2) {
      L.polyline(pts, { color: '#7c5cff', weight: 2, dashArray: '4,4' }).addTo(draftLayer);
    }
    for (const pt of pts) {
      L.circleMarker(pt, { radius: 4, color: '#7c5cff', fillColor: '#7c5cff', fillOpacity: 1 }).addTo(draftLayer);
    }

    hint.innerHTML =
      `Drawing the flood footprint for <b>${escapeHtml(hazardDraft.zone)}</b> — click the map to add corners ` +
      `(${pts.length} placed, 3 needed). ` +
      `<button type="button" id="hazard-save" ${pts.length < 3 ? 'disabled' : ''}>Save footprint</button> ` +
      `<button type="button" id="hazard-undo" ${pts.length === 0 ? 'disabled' : ''}>Undo point</button> ` +
      `<button type="button" id="hazard-cancel">Cancel</button>`;
    hint.classList.remove('hidden');

    document.getElementById('hazard-cancel').addEventListener('click', cancelHazardDraft);
    const undoBtn = document.getElementById('hazard-undo');
    if (undoBtn) {
      undoBtn.addEventListener('click', () => {
        if (hazardDraft && hazardDraft.points.length) {
          hazardDraft.points.pop();
          renderHazardDraft();
        }
      });
    }
    const saveBtn = document.getElementById('hazard-save');
    if (saveBtn) {
      saveBtn.addEventListener('click', async () => {
        saveBtn.disabled = true;
        const { zone, points } = hazardDraft;
        try {
          await setZoneGeometry(zone, ringToGeoJsonPolygon(points));
          cancelHazardDraft();
          await loadAndRenderRiskZones();
          showToast(`Footprint saved for ${escapeHtml(zone)}`, 'default');
        } catch (err) {
          console.error(err);
          alert('Could not save the footprint — check the console.');
          saveBtn.disabled = false;
        }
      });
    }
  }

  document.getElementById('risk-zone-list').addEventListener('click', async (e) => {
    const drawBtn = e.target.closest('.zone-draw');
    if (drawBtn) {
      startHazardDraft(drawBtn.dataset.zone);
      return;
    }
    const addGaugeBtn = e.target.closest('.gauge-add-btn');
    if (addGaugeBtn) {
      const zone = addGaugeBtn.dataset.zone;
      const row = addGaugeBtn.closest('.zone-gauges');
      const station = row.querySelector('.gauge-select').value;
      const armOn = row.querySelector('.gauge-armon').value;
      if (!station) return;
      addGaugeBtn.disabled = true;
      try {
        await addZoneGauge(zone, station, armOn);
        await loadAndRenderRiskZones();
        showToast(`${station} now governs ${escapeHtml(zone)}`, 'default');
      } catch (err) {
        console.error(err);
        alert('Could not map that gauge — check the console (it may already be mapped).');
        addGaugeBtn.disabled = false;
      }
      return;
    }

    const removeGaugeBtn = e.target.closest('.gauge-remove');
    if (removeGaugeBtn) {
      removeGaugeBtn.disabled = true;
      try {
        await removeZoneGauge(removeGaugeBtn.dataset.zone, removeGaugeBtn.dataset.station);
        await loadAndRenderRiskZones();
      } catch (err) {
        console.error(err);
        alert('Could not remove that gauge — check the console.');
        removeGaugeBtn.disabled = false;
      }
      return;
    }

    const clearBtn = e.target.closest('.zone-clear');
    if (clearBtn) {
      clearBtn.disabled = true;
      try {
        await setZoneGeometry(clearBtn.dataset.zone, null);
        await loadAndRenderRiskZones();
      } catch (err) {
        console.error(err);
        alert('Could not clear the footprint — check the console.');
        clearBtn.disabled = false;
      }
    }
  });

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
    } else if (
      e.target.classList.contains('zone-window-start') ||
      e.target.classList.contains('zone-window-end')
    ) {
      const zone = e.target.dataset.zone;
      const row = e.target.closest('.zone-row');
      const start = row.querySelector('.zone-window-start').value;
      const end = row.querySelector('.zone-window-end').value;
      // Both or neither: half a window is meaningless, and silently
      // treating it as "always on" would be a surprise either way.
      if ((start && !end) || (!start && end)) return;
      try {
        await setZoneWindow(zone, start, end);
        await loadAndRenderRiskZones();
      } catch (err) {
        console.error(err);
        alert('Could not update the hazard window — check the console.');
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
    if (e.key !== 'Escape') return;
    if (hazardDraft) cancelHazardDraft();
    else if (placementMode) setPlacementMode(null);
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
    if (hazardDraft) {
      hazardDraft.points.push([event.latlng.lat, event.latlng.lng]);
      renderHazardDraft();
      return;
    }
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

  // ── Community shelters (resident-offered) ──
  async function loadAndRenderCommunityShelters() {
    latestCommunityShelters = await fetchCommunityShelters();
    const listEl = document.getElementById('community-shelter-list');
    listEl.innerHTML = latestCommunityShelters.length
      ? latestCommunityShelters
          .map(
            (s) => `<div class="zone-row">
              <div class="zone-row-main">
                <span class="zone-name">🏠 ${escapeHtml(s.label)}</span>
                <span class="detail">${escapeHtml(s.zone ?? 'zone not set')} &middot; ${escapeHtml(s.status)}${
              s.capacity ? ` &middot; capacity ${s.capacity}` : ''
            }</span>
              </div>
            </div>`
          )
          .join('')
      : '<p class="empty-state">No residents have offered space yet.</p>';
    renderMap(latestIncidents, latestSafePoints);
  }

  // ── Ghost devices (Pulse-Verify) ──
  async function refreshGhostCount() {
    const count = await fetchGhostDeviceCount();
    document.getElementById('ghost-count').textContent = count;
    const btn = document.getElementById('archive-ghosts-btn');
    btn.disabled = count === 0;
    btn.textContent = count === 0 ? 'Nothing to archive' : `Archive ${count} stale device${count === 1 ? '' : 's'}`;
  }

  document.getElementById('archive-ghosts-btn').addEventListener('click', async () => {
    const btn = document.getElementById('archive-ghosts-btn');
    btn.disabled = true;
    try {
      const archived = await archiveGhostDevices();
      showToast(`Archived ${archived} device${archived === 1 ? '' : 's'} with no recent heartbeat`, 'default');
      await refreshGhostCount();
      await loadAndRenderIncidents();
    } catch (err) {
      console.error(err);
      alert('Could not archive — check the console.');
      btn.disabled = false;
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
    const [incidents, checkins, hazards] = await Promise.all([
      fetchIncidents(),
      fetchIncidentCheckins(),
      fetchOpenIncidentHazards(),
    ]);
    if (seq !== incidentsFetchSeq) return; // a newer fetch has since started — ours is stale
    notifyIncidentChanges(latestIncidents, incidents);
    latestIncidents = incidents;
    latestCheckins = checkins;
    incidentHazards = hazards;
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
  loadAndRenderCommunityShelters();
  refreshGhostCount();

  activeChannels.push(subscribeCommunityShelters(() => loadAndRenderCommunityShelters()));
  // The crawler writes readings every 15 minutes; reflect an auto-arm as
  // soon as it lands rather than on the next manual refresh.
  activeChannels.push(subscribeGaugeReadings(() => loadAndRenderRiskZones()));
  activeChannels.push(subscribeIncidents(() => loadAndRenderIncidents()));
  activeChannels.push(subscribeIncidentCheckins(() => loadAndRenderIncidents()));
  activeChannels.push(subscribeSafePoints(() => loadAndRenderSafePoints()));
  activeChannels.push(subscribeRiskZones(() => loadAndRenderRiskZones()));
  activeChannels.push(subscribeZoneExceptions(() => loadAndRenderZoneExceptions()));
  activePollId = startBackgroundPolling(() => loadAndRenderIncidents());
}

/* ── Sidebar panel tabs ───────────────────────────────────────────────────
   Pure view state: no data logic hangs off this, so switching panels can
   never affect what is loaded, subscribed to, or rendered. */
{
  const panels = {
    'panel-tab-live': document.getElementById('panel-live'),
    'panel-tab-setup': document.getElementById('panel-setup'),
  };
  const tabs = Object.keys(panels)
    .map((id) => document.getElementById(id))
    .filter(Boolean);

  function selectPanel(activeTab) {
    for (const tab of tabs) {
      const isActive = tab === activeTab;
      const panel = panels[tab.id];
      tab.classList.toggle('is-active', isActive);
      tab.setAttribute('aria-selected', String(isActive));
      if (panel) panel.classList.toggle('hidden', !isActive);
    }
    // No map.invalidateSize() needed here: the map element already has a
    // ResizeObserver (see initMap) that catches the box change on the
    // narrow stacked layout.
  }

  for (const tab of tabs) {
    tab.addEventListener('click', () => selectPanel(tab));
  }
}

/* ── Connection status ────────────────────────────────────────────────────
   Reports only what the browser actually knows: whether it has a network
   connection at all. It deliberately does not guess at "slow" or claim the
   data is fresh — an unearned "live" indicator on a disaster tool is worse
   than none, because it invites an officer to trust a stale queue. */
{
  const banner = document.getElementById('conn-banner');
  const text = document.getElementById('conn-text');

  function renderConnection() {
    if (!banner || !text) return;
    if (navigator.onLine) {
      banner.classList.add('hidden');
      banner.classList.remove('is-offline');
      return;
    }
    banner.classList.remove('hidden');
    banner.classList.add('is-offline');
    text.textContent = 'Offline — incident list is not updating';
  }

  window.addEventListener('online', renderConnection);
  window.addEventListener('offline', renderConnection);
  renderConnection();
}
