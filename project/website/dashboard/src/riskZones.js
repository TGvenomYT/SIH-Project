import { supabase } from './supabaseClient.js';

// fl_risk_zones is the control surface for LOOPHOLE FIX #1 — Layer-1
// stillness clustering only arms in a zone while it's listed here as
// active. Direct table writes ARE allowed by RLS for officers (unlike
// fl_incidents), since there's no idempotency/precedence hazard here.

export async function fetchRiskZones() {
  const { data, error } = await supabase.from('fl_risk_zones').select('*').order('zone', { ascending: true });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function setZoneActive(zone, active) {
  const { error } = await supabase.from('fl_risk_zones').update({ active }).eq('zone', zone);
  if (error) throw error;
}

export async function setZoneSeverity(zone, severity) {
  const { error } = await supabase.from('fl_risk_zones').update({ severity }).eq('zone', zone);
  if (error) throw error;
}

export async function declareZone(zone, severity = 'watch') {
  const { error } = await supabase.from('fl_risk_zones').insert({ zone, severity, active: true });
  if (error) throw error;
}

export function subscribeRiskZones(onChange) {
  return supabase
    .channel('fl-risk-zones-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_risk_zones' }, onChange)
    .subscribe();
}
