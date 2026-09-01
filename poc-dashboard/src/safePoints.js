import { supabase } from './supabaseClient.js';
import { haversineMeters } from './cluster.js';

export const SAFE_POINT_ICONS = { shelter: '⛺', hospital: '🏥' };
export const SAFE_POINT_LABEL = { shelter: 'Shelter', hospital: 'Hospital' };

export function escapeHtml(str) {
  const div = document.createElement('div');
  div.textContent = str;
  return div.innerHTML;
}

export async function fetchSafePoints() {
  const { data, error } = await supabase.from('safe_points').select('*').order('created_at', { ascending: true });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export async function addSafePoint({ type, name, lat, lng, capacity }) {
  const { error } = await supabase.from('safe_points').insert({ type, name, lat, lng, capacity: capacity ?? null });
  if (error) throw error;
}

export async function deleteSafePoint(id) {
  const { error } = await supabase.from('safe_points').delete().eq('id', id);
  if (error) throw error;
}

// Fires `onChange` on any insert/update/delete — callers just re-fetch and re-render.
export function subscribeSafePoints(onChange) {
  return supabase
    .channel('safe-points-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'safe_points' }, onChange)
    .subscribe();
}

export function nearestSafePoints(safePoints, origin, limit = 8) {
  return safePoints
    .map((p) => ({ ...p, distanceM: haversineMeters(origin, p) }))
    .sort((a, b) => a.distanceM - b.distanceM)
    .slice(0, limit);
}

export function formatDistance(meters) {
  if (meters < 1000) return `${Math.round(meters)}m`;
  return `${(meters / 1000).toFixed(1)}km`;
}
