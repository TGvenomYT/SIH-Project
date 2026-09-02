import { supabase } from './supabaseClient.js';

// fl_zone_exceptions — the permanent fix for coarse zone granularity
// (LOOPHOLE FIX, 2026-09-02, part B): marking a building here does NOT
// turn off Layer-1 detection there — it forces every cluster inside the
// radius through the check-in confirmation (fl_respond_checkin) instead
// of ever auto-escalating straight to high-confidence, regardless of
// time-of-day/device count. A genuine victim inside a marked building is
// still caught if nobody answers the check-in (falls through to the
// existing escalation timeout) — see project/db/schema.sql.

export async function fetchZoneExceptions() {
  const { data, error } = await supabase.from('fl_zone_exceptions').select('*').order('created_at', { ascending: true });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function addZoneException({ zone, label, lat, lng, radiusM }) {
  const { error } = await supabase.from('fl_zone_exceptions').insert({ zone, label, lat, lng, radius_m: radiusM ?? 60 });
  if (error) throw error;
}

export async function deleteZoneException(id) {
  const { error } = await supabase.from('fl_zone_exceptions').delete().eq('id', id);
  if (error) throw error;
}

export function subscribeZoneExceptions(onChange) {
  return supabase
    .channel('fl-zone-exceptions-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_zone_exceptions' }, onChange)
    .subscribe();
}
