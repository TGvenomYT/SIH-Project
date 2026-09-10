import { supabase } from './supabaseClient.js';

// All writes to fl_incidents go through RPCs (see project/db/schema.sql) —
// there is deliberately no direct insert/update RLS policy on the table, so
// this is the only legal way to change one, which is what keeps the
// idempotency/precedence rules from being bypassed by a client.

export async function fetchIncidents() {
  const { data, error } = await supabase
    .from('fl_incidents')
    .select('*')
    .order('reported_at', { ascending: false });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

async function callRpc(name, args) {
  const { data, error } = await supabase.rpc(name, args);
  if (error) throw error;
  return data;
}

// Layer-1.5 check-in responses (see project/db/schema.sql's
// fl_respond_checkin) — fetched in bulk alongside incidents so a card can
// show "N of M checked in safe" without an N+1 query per card.
export async function fetchIncidentCheckins() {
  const { data, error } = await supabase.from('fl_incident_checkins').select('*');
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export const acknowledgeIncident = (id) => callRpc('fl_acknowledge_incident', { p_id: id });
export const dispatchIncident = (id) => callRpc('fl_dispatch_incident', { p_id: id });
export const resolveIncident = (id) => callRpc('fl_resolve_incident', { p_id: id });
export const reopenIncident = (id) => callRpc('fl_reopen_incident', { p_id: id });

// Two-sided resolution: officer PROPOSES, victim CONFIRMS. proposeResolution
// moves an incident to 'resolve_pending' (not 'resolved'); it only becomes
// 'resolved' once the victim calls confirmResolution(id, true). A victim
// answering false drops it back to 'dispatched'. forceResolve is the officer's
// override for an unreachable victim (dead/submerged phone).
export const proposeResolution = (id) => callRpc('fl_propose_resolution', { p_id: id });
export const forceResolve = (id) => callRpc('fl_force_resolve', { p_id: id });
export const confirmResolution = (id, safe) => callRpc('fl_confirm_resolution', { p_id: id, p_safe: safe });

// Idempotent "background jobs" — see db/README.md: no pg_cron on this shared
// instance, so every open dashboard/app polls these on an interval instead.
// Safe to call redundantly from N concurrent clients by design.
export const detectStillnessClusters = () => callRpc('fl_detect_stillness_clusters', {});
export const escalateStaleIncidents = () => callRpc('fl_escalate_stale_incidents', {});

const POLL_MS = 25000;

export function startBackgroundPolling(onChange) {
  const tick = async () => {
    try {
      await detectStillnessClusters();
      await escalateStaleIncidents();
      onChange?.();
    } catch (err) {
      console.error('Background poll failed', err);
    }
  };
  tick();
  return setInterval(tick, POLL_MS);
}

export function subscribeIncidents(onChange) {
  return supabase
    .channel('fl-incidents-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_incidents' }, onChange)
    .subscribe();
}

export function subscribeIncidentCheckins(onChange) {
  return supabase
    .channel('fl-incident-checkins-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_incident_checkins' }, onChange)
    .subscribe();
}
