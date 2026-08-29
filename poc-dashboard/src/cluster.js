export const STALL_MINUTES = 20;
export const CLUSTER_RADIUS_M = 150;
export const CLUSTER_MIN_SIZE = 3;

export function haversineMeters(a, b) {
  const R = 6371000;
  const toRad = (d) => (d * Math.PI) / 180;
  const dLat = toRad(b.lat - a.lat);
  const dLng = toRad(b.lng - a.lng);
  const lat1 = toRad(a.lat);
  const lat2 = toRad(b.lat);
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(lat1) * Math.cos(lat2) * Math.sin(dLng / 2) ** 2;
  return 2 * R * Math.asin(Math.sqrt(h));
}

// Marks a device "stalled" once neither touch nor motion has been seen for
// STALL_MINUTES, checked against wall-clock time so the state advances even
// between DB writes.
export function classifyDevices(devices, now = new Date()) {
  return devices.map((d) => {
    const lastActive = new Date(Math.max(new Date(d.last_touch_at).getTime(), new Date(d.last_motion_at).getTime()));
    const minutesStill = (now.getTime() - lastActive.getTime()) / 60000;
    return { ...d, minutesStill, stalled: minutesStill >= STALL_MINUTES };
  });
}

// Greedy proximity grouping — a simplified stand-in for a real DBSCAN pass.
// Deliberately requires CLUSTER_MIN_SIZE stalled devices within CLUSTER_RADIUS_M
// of each other: a single still phone (or an isolated pair) proves nothing on
// its own and must never surface as a "distress cluster".
export function findClusters(classified) {
  const stalled = classified.filter((d) => d.stalled);
  const visited = new Set();
  const clusters = [];

  for (const d of stalled) {
    if (visited.has(d.id)) continue;
    const group = stalled.filter((o) => !visited.has(o.id) && haversineMeters(d, o) <= CLUSTER_RADIUS_M);
    if (group.length >= CLUSTER_MIN_SIZE) {
      group.forEach((g) => visited.add(g.id));
      clusters.push(group);
    }
  }

  return clusters;
}
