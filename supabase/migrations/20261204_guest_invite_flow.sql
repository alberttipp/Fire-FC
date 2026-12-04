-- Guest invite flow (2026-12-04)
-- Turns silent coach-side guest call-ups into a real, family-facing invite:
-- the guest's parents get push + in-app + email, accept or decline, and the
-- invite auto-expires (12h, capped at kickoff) if unanswered. White-label:
-- works for every club via the event's org_id. Idempotent & additive.

-- 1. Invite state on event_guests ---------------------------------------
alter table public.event_guests
  add column if not exists status       text,
  add column if not exists expires_at   timestamptz,
  add column if not exists responded_at timestamptz;

-- Every existing guest row predates this flow and is already playing —
-- treat as accepted so current rosters don't silently change.
update public.event_guests set status = 'accepted' where status is null;

alter table public.event_guests
  alter column status set default 'pending',
  alter column status set not null;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'event_guests_status_chk') then
    alter table public.event_guests add constraint event_guests_status_chk
      check (status in ('pending','accepted','declined','expired'));
  end if;
end $$;

-- 2. invite_event_guest — pending + notify family + email + expiry -------
create or replace function public.invite_event_guest(p_event_id uuid, p_player_id uuid)
returns uuid
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_org uuid; v_team uuid; v_start timestamptz; v_title text;
  v_count int; v_id uuid; v_expires timestamptz; v_fam record; v_secret text;
begin
  select org_id, team_id, start_time, title into v_org, v_team, v_start, v_title
    from public.events where id = p_event_id;
  if v_org is null then raise exception 'event not found'; end if;
  if not public._rc_is_org_staff(v_org) then raise exception 'not allowed'; end if;
  if not exists (
    select 1 from public.player_teams pt join public.teams t on t.id = pt.team_id
    where pt.player_id = p_player_id and pt.status='active' and t.org_id = v_org and pt.team_id <> v_team
  ) then raise exception 'player is not on a sister team in this club'; end if;

  -- cap: active roster + guests still in play (pending or accepted). A
  -- declined/expired guest frees its reserved spot automatically.
  select (select count(*) from public.player_teams pt where pt.team_id = v_team and pt.status='active')
       + (select count(*) from public.event_guests g where g.event_id = p_event_id and g.status in ('pending','accepted'))
    into v_count;
  if v_count >= 16 then raise exception 'roster is full (16 max for this game)'; end if;

  -- short response window so the coach gets a fast answer, but never past
  -- kickoff (an expired-after-the-game invite is meaningless).
  v_expires := least(now() + interval '12 hours', v_start);

  insert into public.event_guests(event_id, player_id, invited_by, status, expires_at, responded_at)
    values (p_event_id, p_player_id, auth.uid(), 'pending', v_expires, null)
  on conflict (event_id, player_id) do update
    set status = 'pending', expires_at = excluded.expires_at,
        responded_at = null, invited_by = excluded.invited_by
  returning id into v_id;

  -- In-app + push to the guest's family (the reliable channel). Deep-links
  -- the parent dashboard where the accept/decline card renders.
  for v_fam in
    select fm.user_id from public.family_members fm where fm.player_id = p_player_id
    union
    select pl.user_id from public.players pl where pl.id = p_player_id and pl.user_id is not null
  loop
    perform public.enqueue_notification(
      v_fam.user_id, 'guest_invite', '⚽ Guest invite',
      'You''re invited to guest for ' || coalesce(v_title,'a game') || ' — tap to accept',
      '/parent-dashboard?view=schedule', 'guest-' || p_event_id, v_org);
  end loop;

  -- Email (club-aware) via edge fn — fire-and-forget through pg_net so a
  -- mail hiccup can never block or abort the invite. Secret-gated.
  begin
    select decrypted_secret into v_secret from vault.decrypted_secrets where name='internal_dispatch_secret' limit 1;
    perform net.http_post(
      url := 'https://bcfemytoburctssnemwn.supabase.co/functions/v1/guest-invite-notify',
      headers := jsonb_build_object('Content-Type','application/json','X-Internal-Dispatch-Secret', v_secret),
      body := jsonb_build_object('event_id', p_event_id, 'player_id', p_player_id),
      timeout_milliseconds := 1500);
  exception when others then
    raise warning 'invite_event_guest email dispatch failed: %', sqlerrm;
  end;

  return v_id;
end; $function$;

-- 3. respond_event_guest — family accepts / declines --------------------
create or replace function public.respond_event_guest(p_event_id uuid, p_player_id uuid, p_accept boolean)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_status text; v_inviter uuid; v_org uuid; v_pname text; v_title text; v_new text;
begin
  -- authz: caller must be the player's guardian (family_members) or the
  -- player's own linked account.
  if not exists (select 1 from public.family_members fm where fm.player_id = p_player_id and fm.user_id = auth.uid())
     and not exists (select 1 from public.players pl where pl.id = p_player_id and pl.user_id = auth.uid())
  then raise exception 'not allowed'; end if;

  select status, invited_by into v_status, v_inviter
    from public.event_guests where event_id = p_event_id and player_id = p_player_id;
  if v_status is null then raise exception 'invite not found'; end if;
  if v_status = 'expired' then raise exception 'this invite has expired'; end if;

  v_new := case when p_accept then 'accepted' else 'declined' end;
  update public.event_guests set status = v_new, responded_at = now()
    where event_id = p_event_id and player_id = p_player_id;

  -- reflect in RSVP so the guest shows in counts / lineup (definer bypasses RLS)
  insert into public.event_rsvps(event_id, player_id, status)
    values (p_event_id, p_player_id, case when p_accept then 'going' else 'not_going' end)
  on conflict (event_id, player_id) do update set status = excluded.status, updated_at = now();

  -- tell the coach who called them up
  select org_id, title into v_org, v_title from public.events where id = p_event_id;
  select first_name into v_pname from public.players where id = p_player_id;
  if v_inviter is not null then
    perform public.enqueue_notification(v_inviter, 'guest_invite',
      coalesce(v_pname,'A player') || (case when p_accept then ' is IN' else ' can''t make it' end) || ' (guest)',
      'For ' || coalesce(v_title,'a game'),
      '/dashboard?view=calendar', 'guest-' || p_event_id, v_org);
  end if;
  return v_new;
end; $function$;

-- 4. list_my_guest_invites — pending invites for the logged-in family ----
create or replace function public.list_my_guest_invites()
returns table(event_id uuid, player_id uuid, player_name text, title text,
              start_time timestamptz, location_name text, team_name text, expires_at timestamptz)
language sql stable security definer set search_path to 'public'
as $function$
  select g.event_id, g.player_id,
         trim(p.first_name || ' ' || coalesce(p.last_name,'')),
         e.title, e.start_time, e.location_name, t.name, g.expires_at
  from public.event_guests g
  join public.events  e on e.id = g.event_id
  join public.players p on p.id = g.player_id
  left join public.teams t on t.id = e.team_id
  where g.status = 'pending' and g.expires_at > now()
    and (
      exists (select 1 from public.family_members fm where fm.player_id = g.player_id and fm.user_id = auth.uid())
      or exists (select 1 from public.players pl where pl.id = g.player_id and pl.user_id = auth.uid())
    )
  order by e.start_time;
$function$;

-- 5. expire_stale_guest_invites — cron'd auto-expiry ---------------------
create or replace function public.expire_stale_guest_invites()
returns int
language plpgsql security definer set search_path to 'public'
as $function$
declare v_row record; v_n int := 0;
begin
  for v_row in
    update public.event_guests set status = 'expired'
      where status = 'pending' and expires_at <= now()
      returning event_id, player_id, invited_by
  loop
    v_n := v_n + 1;
    if v_row.invited_by is not null then
      perform public.enqueue_notification(v_row.invited_by, 'guest_invite',
        'Guest invite expired',
        (select coalesce(first_name,'A player') from public.players where id = v_row.player_id)
          || ' didn''t respond in time — the spot is open again.',
        '/dashboard?view=calendar', 'guest-' || v_row.event_id,
        (select org_id from public.events where id = v_row.event_id));
    end if;
  end loop;
  return v_n;
end; $function$;

do $$ begin perform cron.unschedule('expire-guest-invites'); exception when others then null; end $$;
select cron.schedule('expire-guest-invites', '*/15 * * * *', $$ select public.expire_stale_guest_invites(); $$);

-- 6. list_event_guests — surface status + expiry to the coach UI ---------
drop function if exists public.list_event_guests(uuid);
create or replace function public.list_event_guests(p_event_id uuid)
returns table(player_id uuid, first_name text, last_name text, jersey_number integer,
              home_team text, rsvp_status text, status text, expires_at timestamptz)
language sql stable security definer set search_path to 'public'
as $function$
  with ev as (select id, org_id from public.events where id = p_event_id)
  select p.id, p.first_name, p.last_name, p.jersey_number, t.name,
    (select r.status from public.event_rsvps r where r.event_id = p_event_id and r.player_id = p.id),
    g.status, g.expires_at
  from ev
  join public.event_guests g on g.event_id = p_event_id
  join public.players p on p.id = g.player_id
  left join public.teams t on t.id = p.team_id
  where public._rc_is_org_staff(ev.org_id)
  order by p.first_name;
$function$;

-- 7. Grants (new public fns get no auto Data API grants) -----------------
grant execute on function public.invite_event_guest(uuid, uuid)            to authenticated, service_role;
grant execute on function public.respond_event_guest(uuid, uuid, boolean)  to authenticated, service_role;
grant execute on function public.list_my_guest_invites()                   to authenticated, service_role;
grant execute on function public.list_event_guests(uuid)                   to authenticated, service_role;
grant execute on function public.expire_stale_guest_invites()              to service_role;
