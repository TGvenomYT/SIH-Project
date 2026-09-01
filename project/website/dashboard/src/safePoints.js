import { supabase } from './supabaseClient.js';
import { haversineMeters } from './geo.js';

export const SAFE_POINT_ICONS = { shelter: '⛺', hospital: '🏥' };
export const SAFE_POINT_LABEL = { shelter: 'Shelter', hospital: 'Hospital' };

export function escapeHtml(str) {
  const div = document.createElement('div');
  div.textContent = str;
  return div.innerHTML;
}

// escapeHtml() only escapes &<> — correct for a text NODE, but a double
// quote is meaningless there so it passes through untouched. That makes it
// unsafe to reuse inside a double-quoted HTML ATTRIBUTE (e.g. data-zone="...")
// — a value containing `" onmouseover="...` would break out of the
// attribute. Use this instead for any attribute-context interpolation.
export function escapeAttr(str) {
  return escapeHtml(str).replaceAll('"', '&quot;');
}

export async function fetchSafePoints() {
  const { data, error } = await supabase.from('fl_safe_points').select('*').order('created_at', { ascending: true });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function addSafePoint({ type, name, lat, lng, capacity }) {
  const { error } = await supabase.from('fl_safe_points').insert({ type, name, lat, lng, capacity: capacity ?? null });
  if (error) throw error;
}

export async function deleteSafePoint(id) {
  const { error } = await supabase.from('fl_safe_points').delete().eq('id', id);
  if (error) throw error;
}

export function subscribeSafePoints(onChange) {
  return supabase
    .channel('fl-safe-points-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_safe_points' }, onChange)
    .subscribe();
}

export function nearestSafePoints(safePoints, origin, limit = 8) {
  return safePoints
    .map((p) => ({ ...p, distanceM: haversineMeters(origin, p) }))
    .sort((a, b) => a.distanceM - b.distanceM)
    .slice(0, limit);
}
