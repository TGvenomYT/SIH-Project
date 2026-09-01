import { supabase } from './supabaseClient.js';

// Officer session state. Unlike the victim/bystander flows (anonymous
// sign-in, no password, no fl_profiles row required), the dashboard is
// gated: a real Supabase Auth account PLUS an fl_profiles row (created at
// signup) are both required before any incident data is shown.

export async function getSession() {
  const { data } = await supabase.auth.getSession();
  return data.session ?? null;
}

export async function getProfile(userId) {
  const { data, error } = await supabase.from('fl_profiles').select('*').eq('id', userId).maybeSingle();
  if (error) {
    console.error(error);
    return null;
  }
  return data;
}

export async function signUp({ email, password, fullName, station }) {
  const { data, error } = await supabase.auth.signUp({ email, password });
  if (error) throw error;
  const user = data.user;
  if (!user) {
    // Email confirmation is required by this Supabase instance's auth
    // settings before a session exists — surface that clearly rather than
    // silently failing to create a profile.
    throw new Error('Signup started but no session was returned — check whether email confirmation is required.');
  }
  const { error: profileError } = await supabase
    .from('fl_profiles')
    .insert({ id: user.id, full_name: fullName, station: station || null });
  if (profileError) throw profileError;
  return data.session;
}

export async function signIn({ email, password }) {
  const { data, error } = await supabase.auth.signInWithPassword({ email, password });
  if (error) throw error;
  return data.session;
}

export async function signOut() {
  await supabase.auth.signOut();
}

export function onAuthStateChange(cb) {
  return supabase.auth.onAuthStateChange((_event, session) => cb(session));
}
