import { supabase } from './supabaseClient.js';

// CWC river gauges (fl_flood_gauges / fl_zone_gauges / fl_gauge_readings).
//
// These are what let Layer-1 arming stop being a switch someone has to
// remember to flip: a crawler pulls the Central Water Commission's live
// flood-forecast feed every 15 minutes and the database decides what to
// arm from it (see project/db/migrations/2026-09-06_cwc-gauge-arming.sql).
//
// Which gauge governs which ward is deliberately an officer's choice, not
// a nearest-station guess — the closest gauge by straight-line distance is
// often the wrong river, the wrong side of a barrage, or upstream of a
// confluence.

export async function fetchZoneGaugeStatus() {
  const { data, error } = await supabase.rpc('fl_zone_gauge_status');
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

/// Gauges we have actually heard from, newest observation first — the
/// realistic candidates for an officer to map.
export async function fetchGaugeCatalog() {
  const { data, error } = await supabase
    .from('fl_flood_gauges')
    .select('station_code, name, river, state')
    .order('name', { ascending: true, nullsFirst: false })
    .limit(500);
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function addZoneGauge(zone, stationCode, armOn = 'WARNING') {
  const { error } = await supabase
    .from('fl_zone_gauges')
    .insert({ zone, station_code: stationCode, arm_on: armOn });
  if (error) throw error;
}

export async function removeZoneGauge(zone, stationCode) {
  const { error } = await supabase
    .from('fl_zone_gauges')
    .delete()
    .eq('zone', zone)
    .eq('station_code', stationCode);
  if (error) throw error;
}

export function subscribeGaugeReadings(onChange) {
  return supabase
    .channel('fl-gauge-readings-changes')
    .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'fl_gauge_readings' }, onChange)
    .subscribe();
}

export const GAUGE_STATUS_LABEL = {
  NORMAL: 'normal',
  WARNING: 'above warning',
  DANGER: 'above danger',
  EXTREME: 'extreme',
};
