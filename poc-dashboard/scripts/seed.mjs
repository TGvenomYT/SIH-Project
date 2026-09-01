import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_ANON_KEY;

if (!url || !key) {
  console.error('Missing VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY — copy .env.example to .env and fill them in first.');
  process.exit(1);
}

const supabase = createClient(url, key);

// Three mock wards. Zone B gets a real 7-device cluster (above the min-cluster-size
// of 3 used in src/cluster.js). Zone C gets only 2 stalled devices on purpose, to
// prove the detector does NOT flag an isolated pair as a distress cluster.
// Zone B's original centroid sat inside the Adyar river channel itself on the
// map — nudged ~450m west onto the near bank so pins read as "riverside ward",
// not "in the river".
const ZONES = [
  { name: 'Zone A — Riverside Ward', lat: 13.0850, lng: 80.2101, count: 16, stalledCount: 0 },
  { name: 'Zone B — Low-Lying Ward', lat: 13.0180, lng: 80.2305, count: 18, stalledCount: 7 },
  { name: 'Zone C — Relief Route Ward', lat: 12.9750, lng: 80.2200, count: 12, stalledCount: 2 },
];

// Demo shelters/hospitals — normally placed live from the authority dashboard,
// seeded here too so a fresh reseed still has something for the victim minimap
// to show without anyone having to click through the placement flow first.
const SAFE_POINTS = [
  { type: 'shelter', name: 'Zone A Relief Camp', lat: 13.0910, lng: 80.2050, capacity: 120 },
  { type: 'hospital', name: 'Riverside General Hospital', lat: 13.0795, lng: 80.2140, capacity: null },
  { type: 'shelter', name: 'Zone B Community Hall', lat: 13.0230, lng: 80.2260, capacity: 200 },
  { type: 'hospital', name: 'Low-Lying Ward Clinic', lat: 13.0140, lng: 80.2350, capacity: null },
  { type: 'shelter', name: 'Zone C School Shelter', lat: 12.9800, lng: 80.2150, capacity: 80 },
];

// A stalled/distressed fix is more likely degraded (device down low, against a
// body, partly indoors) than a normal outdoor open-sky reading.
function mockAccuracy(isStalled) {
  return isStalled ? 18 + Math.random() * 27 : 6 + Math.random() * 14;
}

function jitterLat(lat, meters) {
  return lat + (Math.random() - 0.5) * 2 * (meters / 111320);
}
function jitterLng(lat, lng, meters) {
  const degPerMeterLng = 1 / (111320 * Math.cos((lat * Math.PI) / 180));
  return lng + (Math.random() - 0.5) * 2 * meters * degPerMeterLng;
}

async function main() {
  console.log('Clearing previous demo data (seeded devices, past SOS/bystander demo rows)...');
  // Reseeding used to only clear "Device-*" rows, leaving every bystander report
  // and victim-app SOS from earlier rehearsals piled up on the map. This clears
  // everything this app ever writes, since the table holds nothing else.
  const { error: delErr } = await supabase
    .from('devices')
    .delete()
    .or("label.like.Device-%,zone.eq.Live SOS,zone.eq.Bystander Report");
  if (delErr) {
    console.error(delErr);
    process.exit(1);
  }

  const rows = [];
  const now = Date.now();
  let n = 1;

  for (const zone of ZONES) {
    const stalledCenterLat = jitterLat(zone.lat, 70);
    const stalledCenterLng = jitterLng(zone.lat, zone.lng, 70);

    for (let i = 0; i < zone.count; i++) {
      const isStalled = i < zone.stalledCount;
      // Jitter magnitudes are tuned to look like real GPS spread (a phone that
      // hasn't moved reads within ~20m of itself; a live ward stays within a
      // couple of blocks), not scattered across the whole neighbourhood.
      const lat = isStalled ? jitterLat(stalledCenterLat, 20) : jitterLat(zone.lat, 130);
      const lng = isStalled
        ? jitterLng(stalledCenterLat, stalledCenterLng, 20)
        : jitterLng(zone.lat, zone.lng, 130);
      const minutesAgo = isStalled ? 25 + Math.random() * 20 : Math.random() * 4;
      const ts = new Date(now - minutesAgo * 60000).toISOString();

      rows.push({
        label: `Device-${String(n).padStart(3, '0')}`,
        zone: zone.name,
        lat,
        lng,
        accuracy_m: Math.round(mockAccuracy(isStalled) * 10) / 10,
        battery_pct: isStalled ? Math.round(10 + Math.random() * 30) : Math.round(50 + Math.random() * 50),
        last_touch_at: ts,
        last_motion_at: ts,
      });
      n++;
    }
  }

  console.log(`Inserting ${rows.length} mock devices...`);
  const { error: insErr } = await supabase.from('devices').insert(rows);
  if (insErr) {
    console.error(insErr);
    process.exit(1);
  }

  console.log('Clearing previous demo shelters/hospitals...');
  const { error: spDelErr } = await supabase.from('safe_points').delete().not('id', 'is', null);
  if (spDelErr) {
    console.error(spDelErr);
    process.exit(1);
  }

  console.log(`Inserting ${SAFE_POINTS.length} demo shelters/hospitals...`);
  const { error: spInsErr } = await supabase.from('safe_points').insert(SAFE_POINTS);
  if (spInsErr) {
    console.error(spInsErr);
    process.exit(1);
  }

  console.log('Done. Zone B has a 7-device distress cluster; Zone C has 2 stalled devices that should stay unflagged.');
}

main();
