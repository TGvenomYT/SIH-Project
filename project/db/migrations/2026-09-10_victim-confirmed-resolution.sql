-- ============================================================
-- Two-sided resolution — an officer PROPOSES resolve; the incident is only
-- REGISTERED resolved once the VICTIM confirms they are safe (the "won"
-- path). If the victim says they are still in danger ("lost"), it drops back
-- to 'dispatched'. The officer keeps a force-resolve for the case the whole
-- product exists for: a victim whose phone is dead/submerged/unreachable.
-- Additive only — existing statuses, columns and RPCs are untouched.
-- ============================================================

alter table fl_incidents drop constraint if exists fl_incidents_status_check;
alter table fl_incidents add constraint fl_incidents_status_check
  check (status in ('new','acknowledged','dispatched','resolve_pending','resolved','cancelled'));

alter table fl_incidents
  add column if not exists resolve_proposed_at  timestamptz,
  add column if not exists resolve_proposed_by  uuid references fl_profiles(id),
  add column if not exists victim_response      text
    check (victim_response is null or victim_response in ('safe','still_in_danger')),
  add column if not exists victim_responded_at  timestamptz;

-- Officer proposes → resolve_pending (clears any prior victim answer so a
-- re-proposed incident starts a fresh confirmation).
create or replace function fl_propose_resolution(p_id uuid)
returns fl_incidents language plpgsql security definer set search_path=public as $$
declare v_row fl_incidents;
begin
  perform fl_require_officer();
  update fl_incidents
    set status='resolve_pending',
        resolve_proposed_at=now(), resolve_proposed_by=auth.uid(),
        victim_response=null, victim_responded_at=null
    where id=p_id and status in ('new','acknowledged','dispatched')
    returning * into v_row;
  if v_row.id is null then select * into v_row from fl_incidents where id=p_id; end if;
  return v_row;
end; $$;

-- Victim confirms. p_safe true → resolved (won); false → back to dispatched
-- (lost). NOT officer-gated — this is the victim's call — and guarded to a
-- resolve_pending incident so a stray call can never close a live one.
create or replace function fl_confirm_resolution(p_id uuid, p_safe boolean)
returns fl_incidents language plpgsql security definer set search_path=public as $$
declare v_row fl_incidents;
begin
  update fl_incidents
    set victim_response     = case when p_safe then 'safe' else 'still_in_danger' end,
        victim_responded_at = now(),
        status              = case when p_safe then 'resolved' else 'dispatched' end,
        resolved_at         = case when p_safe then now() else resolved_at end
    where id=p_id and status='resolve_pending'
    returning * into v_row;
  if v_row.id is null then select * into v_row from fl_incidents where id=p_id; end if;
  return v_row;
end; $$;

-- Officer override for an unreachable victim. Closes without confirmation and
-- records it as officer-resolved (no victim_response), so the audit trail
-- shows it was NOT victim-confirmed.
create or replace function fl_force_resolve(p_id uuid)
returns fl_incidents language plpgsql security definer set search_path=public as $$
declare v_row fl_incidents;
begin
  perform fl_require_officer();
  update fl_incidents
    set status='resolved', resolved_at=now(), resolved_by=auth.uid()
    where id=p_id and status in ('resolve_pending','dispatched','acknowledged','new')
    returning * into v_row;
  if v_row.id is null then select * into v_row from fl_incidents where id=p_id; end if;
  return v_row;
end; $$;

grant execute on function fl_propose_resolution to authenticated;
grant execute on function fl_confirm_resolution to authenticated;
grant execute on function fl_force_resolve       to authenticated;
