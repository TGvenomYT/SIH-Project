import './style.css';
import 'leaflet/dist/leaflet.css';
import L from 'leaflet';
import { supabase } from './supabaseClient.js';
import { classifyDevices, findClusters, haversineMeters } from './cluster.js';

const COLORS = { active: '#4fb3ae', stalled: '#d99a3f', cluster: '#e2603f' };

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

function renderAll(devices) {
  const now = new Date();
  const classified = classifyDevices(devices, now);
  const clusters = findClusters(classified);
  const clusteredIds = new Set(clusters.flat().map((d) => d.id));

  markersLayer.clearLayers();
  clusterCirclesLayer.clearLayers();
  accuracyLayer.clearLayers();

  for (const d of classified) {
    const isClustered = clusteredIds.has(d.id);
    const color = isClustered ? COLORS.cluster : d.stalled ? COLORS.stalled : COLORS.active;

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
      html: `<div class="device-dot${isClustered ? ' cluster-flagged' : ''}" style="width:14px;height:14px;background:${color}"></div>`,
      iconSize: [14, 14],
      iconAnchor: [7, 7],
    });

    const marker = L.marker([d.lat, d.lng], { icon }).addTo(markersLayer);
    marker.bindPopup(
      `<b>${d.label}</b><br>${d.zone}<br>${d.lat.toFixed(5)}, ${d.lng.toFixed(5)}<br>battery ${d.battery_pct}%<br>still for ${Math.round(d.minutesStill)}m<br>±${Math.round(d.accuracy_m)}m accuracy` +
        (isClustered ? `<br><b style="color:${COLORS.cluster}">distress cluster</b>` : '')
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

  document.getElementById('stat-total').textContent = classified.length;
  document.getElementById('stat-stalled').textContent = classified.filter((d) => d.stalled).length;
  document.getElementById('stat-clusters').textContent = clusters.length;

  const listEl = document.getElementById('cluster-list');
  if (clusters.length === 0) {
    listEl.innerHTML = '<p class="empty-state">No clusters detected yet.</p>';
  } else {
    listEl.innerHTML = clusters
      .map((group) => {
        const maxStill = Math.max(...group.map((d) => d.minutesStill));
        return `<div class="cluster-card">
          <div class="zone">${group[0].zone}</div>
          <div class="detail">${group.length} devices &middot; stalled up to ${Math.round(maxStill)}m</div>
        </div>`;
      })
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
    const classified = classifyDevices(latestDevices, now);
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
