import { supabase } from './supabaseClient.js';

// Homes residents have offered as shelter (fl_community_shelters).
// Officers get a read-only view for coordination — they can see that
// capacity exists and where, but the request/approve handshake belongs to
// the residents involved and is not an officer action.
export async function fetchCommunityShelters() {
  const { data, error } = await supabase
    .from('fl_community_shelters')
    .select('*')
    .neq('status', 'closed')
    .order('created_at', { ascending: true });
  if (error) {
    console.error(error);
    return [];
  }
  return data ?? [];
}

export function subscribeCommunityShelters(onChange) {
  return supabase
    .channel('fl-community-shelters-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'fl_community_shelters' }, onChange)
    .subscribe();
}
