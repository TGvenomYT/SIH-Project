import { supabase } from './supabaseClient.js';

// Dynamic hazard overlay + device hygiene, both added 2026-09-05.
//
// A risk zone used to be a bare NAME — enough to arm Layer-1 detection,
// but nothing a map could draw. `geojson` gives it a real footprint, and
// the optional IST window says when that footprint should read as hot.
// The window deliberately does NOT gate detection (see the migration's
// comment): it decides what officers see highlighted, never whether a
// victim is looked for.

export async function fetchHazardZones() {
  const { data, error } = await supabase.rpc('fl_hazard_zones');
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function setZoneGeometry(zone, geojson) {
  const { error } = await supabase.from('fl_risk_zones').update({ geojson }).eq('zone', zone);
  if (error) throw error;
}

export async function setZoneWindow(zone, startIst, endIst) {
  const { error } = await supabase
    .from('fl_risk_zones')
    .update({ window_start_ist: startIst || null, window_end_ist: endIst || null })
    .eq('zone', zone);
  if (error) throw error;
}

// Which open incidents fall inside an actively-hazardous footprint. One
// call per refresh, and the point-in-polygon test lives in SQL
// (fl_point_in_geojson) so there is no second implementation here to
// drift out of agreement with the one the database uses.
export async function fetchOpenIncidentHazards() {
  const { data, error } = await supabase.rpc('fl_open_incident_hazards');
  if (error) {
    console.error(error);
    return new Map();
  }
  return new Map((data ?? []).map((row) => [row.incident_id, row]));
}

// ── Ghost devices (Pulse-Verify) ──
// Deliberately officer-triggered rather than folded into the 25s
// background poll: archiving is what makes a stale device stop feeding
// Layer 1, and doing that silently on a timer would quietly delete
// seeded/demo devices mid-presentation with no visible cause. Any real
// heartbeat from the device un-archives it automatically.
export async function fetchGhostDeviceCount() {
  const { data, error } = await supabase.rpc('fl_ghost_device_count', { p_stale_hours: 4 });
  if (error) {
    console.error(error);
    return 0;
  }
  return data ?? 0;
}

export async function archiveGhostDevices() {
  const { data, error } = await supabase.rpc('fl_archive_ghost_devices', { p_stale_hours: 4 });
  if (error) throw error;
  return data ?? 0;
}
