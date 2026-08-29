import './style.css';
import 'leaflet/dist/leaflet.css';
import L from 'leaflet';
import { supabase } from './supabaseClient.js';
import { classifyDevices, findClusters, haversineMeters } from './cluster.js';
import './victimApp.js';
import './bystanderApp.js';

const COLORS = {
  active: '#4fb3ae',
  stalled: '#d99a3f',
  cluster: '#e2603f',
  sos: '#d6489a',
  bystander: '#5b8def',
  resolved: '#5a6b64',
};

const STATUS_FLOW = ['new', 'acknowledged', 'dispatched', 'resolved'];
const STATUS_LABEL = { new: 'New', acknowledged: 'Acknowledged', dispatched: 'Team dispatched', resolved: 'Resolved' };
const NEXT_ACTION_LABEL = { new: 'Acknowledge', acknowledged: 'Dispatch team', dispatched: 'Mark resolved' };

async function advanceStatus(ids, currentStatus, btn) {
  const next = STATUS_FLOW[STATUS_FLOW.indexOf(currentStatus) + 1];
  if (!next) return;
  if (btn) btn.disabled = true;
  const { error } = await supabase.from('devices').update({ status: next }).in('id', ids);
  if (error) {
    console.error(error);
    alert('Could not update status — check the browser console.');
    if (btn) btn.disabled = false;
  }
  // On success the realtime subscription re-fetches and re-renders with the new state.
}

function bindStatusActions(containerId) {
  document.getElementById(containerId).addEventListener('click', (event) => {
    const btn = event.target.closest('.advance-btn');
    if (!btn) return;
    advanceStatus(btn.dataset.ids.split(','), btn.dataset.status, btn);
  });
}

const map = L.map('map', { zoomControl: true }).setView([13.02, 80.22], 11);
L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
  attribution: '&copy; OpenStreetMap contributors',
  maxZoom: 19,
}).addTo(map);

const accuracyLayer = L.layerGroup().addTo(map);
const clusterCirclesLayer = L.layerGroup().addTo(map);
const markersLayer = L.layerGroup().addTo(map);

let latestDevices = [];
let mapFitted = false;

function escapeHtml(str) {
  const div = document.createElement('div');
  div.textContent = str;
  return div.innerHTML;
}

function renderAll(devices) {
  const now = new Date();
  const resolvedDevices = devices.filter((d) => d.status === 'resolved');
  const activeDevices = devices.filter((d) => d.status !== 'resolved');
  const classified = classifyDevices(activeDevices, now);
  const clusters = findClusters(classified);
  const clusteredIds = new Set(clusters.flat().map((d) => d.id));

  markersLayer.clearLayers();
  clusterCirclesLayer.clearLayers();
  accuracyLayer.clearLayers();

  for (const d of resolvedDevices) {
    const icon = L.divIcon({
      className: '',
      html: `<div class="device-dot" style="width:10px;height:10px;background:transparent;border:2px solid ${COLORS.resolved}"></div>`,
      iconSize: [10, 10],
      iconAnchor: [5, 5],
    });
    L.marker([d.lat, d.lng], { icon, opacity: 0.7 })
      .addTo(markersLayer)
      .bindPopup(`<b>${d.label}</b><br>${d.zone}<br><b style="color:${COLORS.resolved}">resolved</b>`);
  }

  for (const d of classified) {
    const isClustered = clusteredIds.has(d.id);
    const isConfirmedSos = d.zone === 'Live SOS' && !isClustered;
    const isBystanderReport = d.zone === 'Bystander Report' && !isClustered;
    const color = isConfirmedSos
      ? COLORS.sos
      : isBystanderReport
        ? COLORS.bystander
        : isClustered
          ? COLORS.cluster
          : d.stalled
            ? COLORS.stalled
            : COLORS.active;

    // The dot marks the reported fix; this ring is the honest part — the OS's
    // own accuracy radius, not a claim that the victim is exactly at the dot.
    L.circle([d.lat, d.lng], {
      radius: d.accuracy_m,
      color,
      weight: 1,
      opacity: 0.5,
      fillColor: color,
      fillOpacity: 0.12,
    }).addTo(accuracyLayer);

    const icon = L.divIcon({
      className: '',
      html: `<div class="device-dot${isClustered || isConfirmedSos || isBystanderReport ? ' cluster-flagged' : ''}" style="width:14px;height:14px;background:${color};--pulse-color:${color}"></div>`,
      iconSize: [14, 14],
      iconAnchor: [7, 7],
    });

    const marker = L.marker([d.lat, d.lng], { icon }).addTo(markersLayer);
    marker.bindPopup(
      `<b>${d.label}</b><br>${d.zone}<br>${d.lat.toFixed(5)}, ${d.lng.toFixed(5)}<br>battery ${d.battery_pct}%<br>still for ${Math.round(d.minutesStill)}m<br>±${Math.round(d.accuracy_m)}m accuracy` +
        (d.note ? `<br>&ldquo;${escapeHtml(d.note)}&rdquo;` : '') +
        (isClustered
          ? `<br><b style="color:${COLORS.cluster}">distress cluster</b>`
          : isConfirmedSos
            ? `<br><b style="color:${COLORS.sos}">confirmed SOS (victim app)</b>`
            : isBystanderReport
              ? `<br><b style="color:${COLORS.bystander}">bystander report</b>`
              : '')
    );
  }

  for (const group of clusters) {
    const centroid = group.reduce(
      (acc, d) => ({ lat: acc.lat + d.lat / group.length, lng: acc.lng + d.lng / group.length }),
      { lat: 0, lng: 0 }
    );
    // Hug the cluster's real spread (+15m padding) instead of a flat radius —
    // a fixed circle looks sloppy once you zoom in far enough to see it's way
    // bigger than the devices it's supposedly grouping.
    const spread = Math.max(...group.map((d) => haversineMeters(centroid, d))) + 15;
    L.circle([centroid.lat, centroid.lng], {
      radius: spread,
      color: COLORS.cluster,
      weight: 1,
      fillColor: COLORS.cluster,
      fillOpacity: 0.1,
    }).addTo(clusterCirclesLayer);
  }

  document.getElementById('stat-total').textContent = devices.length;
  document.getElementById('stat-stalled').textContent = classified.filter((d) => d.stalled).length;
  document.getElementById('stat-clusters').textContent = clusters.length;

  function statusFooter(ids, status) {
    const nextLabel = NEXT_ACTION_LABEL[status];
    return `<div class="card-footer">
      <span class="status-pill">${STATUS_LABEL[status] ?? status}</span>
      ${nextLabel ? `<button type="button" class="advance-btn" data-ids="${ids.join(',')}" data-status="${status}">${nextLabel}</button>` : ''}
    </div>`;
  }

  const clusterListEl = document.getElementById('cluster-list');
  if (clusters.length === 0) {
    clusterListEl.innerHTML = '<p class="empty-state">No clusters detected yet.</p>';
  } else {
    clusterListEl.innerHTML = clusters
      .map((group) => {
        const maxStill = Math.max(...group.map((d) => d.minutesStill));
        return `<div class="cluster-card">
          <div class="zone">${group[0].zone}</div>
          <div class="detail">${group.length} devices &middot; stalled up to ${Math.round(maxStill)}m</div>
          ${statusFooter(group.map((d) => d.id), group[0].status)}
        </div>`;
      })
      .join('');
  }

  const sosDevices = classified.filter((d) => d.zone === 'Live SOS' && !clusteredIds.has(d.id));
  const sosListEl = document.getElementById('sos-list');
  if (sosDevices.length === 0) {
    sosListEl.innerHTML = '<p class="empty-state">No SOS signals right now.</p>';
  } else {
    sosListEl.innerHTML = sosDevices
      .map(
        (d) => `<div class="cluster-card card-sos">
          <div class="zone">${d.label}</div>
          <div class="detail">${d.lat.toFixed(5)}, ${d.lng.toFixed(5)} &middot; ±${Math.round(d.accuracy_m)}m</div>
          ${statusFooter([d.id], d.status)}
        </div>`
      )
      .join('');
  }

  const bystanderDevices = classified.filter((d) => d.zone === 'Bystander Report' && !clusteredIds.has(d.id));
  const bystanderListEl = document.getElementById('bystander-list');
  if (bystanderDevices.length === 0) {
    bystanderListEl.innerHTML = '<p class="empty-state">No bystander reports yet.</p>';
  } else {
    bystanderListEl.innerHTML = bystanderDevices
      .map(
        (d) => `<div class="cluster-card card-bystander">
          <div class="zone">${d.lat.toFixed(5)}, ${d.lng.toFixed(5)}</div>
          ${d.note ? `<div class="note">&ldquo;${escapeHtml(d.note)}&rdquo;</div>` : ''}
          ${statusFooter([d.id], d.status)}
        </div>`
      )
      .join('');
  }
}

async function loadAndRender() {
  const { data, error } = await supabase.from('devices').select('*');
  if (error) {
    console.error(error);
    return;
  }
  latestDevices = data ?? [];
  if (!mapFitted && latestDevices.length) {
    map.fitBounds(L.latLngBounds(latestDevices.map((d) => [d.lat, d.lng])).pad(0.2));
    mapFitted = true;
  }
  renderAll(latestDevices);
}

loadAndRender();
bindStatusActions('cluster-list');
bindStatusActions('sos-list');
bindStatusActions('bystander-list');

supabase
  .channel('devices-changes')
  .on('postgres_changes', { event: '*', schema: 'public', table: 'devices' }, () => loadAndRender())
  .subscribe();

// Wall-clock re-evaluation: a device can cross the stall threshold purely from
// time passing, with no DB write at all, so re-render on a timer too.
setInterval(() => renderAll(latestDevices), 15000);

function smallJitter(v, meters, lat) {
  const degPerMeter = 1 / (111320 * (lat !== undefined ? Math.cos((lat * Math.PI) / 180) : 1));
  return v + (Math.random() - 0.5) * 2 * meters * degPerMeter;
}

const simulateBtn = document.getElementById('simulate-btn');
simulateBtn.addEventListener('click', async () => {
  simulateBtn.disabled = true;
  try {
    const now = new Date();
    const classified = classifyDevices(
      latestDevices.filter((d) => d.status !== 'resolved' && d.zone !== 'Live SOS' && d.zone !== 'Bystander Report'),
      now
    );
    const activeByZone = new Map();
    for (const d of classified) {
      if (d.stalled) continue;
      if (!activeByZone.has(d.zone)) activeByZone.set(d.zone, []);
      activeByZone.get(d.zone).push(d);
    }
    const [zone, pool] = [...activeByZone.entries()].sort((a, b) => b[1].length - a[1].length)[0] ?? [];
    if (!pool || pool.length < 3) {
      alert('Not enough active devices left to simulate a new distress cluster.');
      return;
    }

    const target = pool.slice(0, Math.min(5, pool.length));
    const centroid = target.reduce(
      (acc, d) => ({ lat: acc.lat + d.lat / target.length, lng: acc.lng + d.lng / target.length }),
      { lat: 0, lng: 0 }
    );
    const staleTs = new Date(Date.now() - 25 * 60000).toISOString();

    const updates = target.map((d) => ({
      id: d.id,
      label: d.label,
      zone: d.zone,
      battery_pct: d.battery_pct,
      lat: smallJitter(centroid.lat, 20),
      lng: smallJitter(centroid.lng, 20, centroid.lat),
      accuracy_m: Math.round((18 + Math.random() * 27) * 10) / 10,
      last_touch_at: staleTs,
      last_motion_at: staleTs,
    }));

    const { error } = await supabase.from('devices').upsert(updates);
    if (error) throw error;
    console.log(`Simulated a stall across ${updates.length} devices in ${zone}`);
  } catch (err) {
    console.error(err);
    alert('Could not simulate the event — check the browser console.');
  } finally {
    simulateBtn.disabled = false;
  }
});
