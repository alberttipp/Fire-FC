-- Surface ACCEPTED guest players in the family-facing attendance panel.
-- list_event_guests is staff-only (_rc_is_org_staff), and RLS scopes parents
-- to their own kid's team, so a parent cannot read a guest's players/event_rsvps
-- row (guests live on a sister team). This security-definer fn returns just the
-- display fields for accepted guests to anyone allowed to see THIS event's
-- attendance: org staff, the event team's staff, or a family on the event team.
create or replace function public.list_event_accepted_guests(p_event_id uuid)
returns table(player_id uuid, first_name text, last_name text,
              jersey_number integer, rsvp_status text)
language sql stable security definer set search_path to 'public'
as $function$
  with ev as (select id, team_id, org_id from public.events where id = p_event_id)
  select p.id, p.first_name, p.last_name, p.jersey_number,
    coalesce((select r.status from public.event_rsvps r
              where r.event_id = p_event_id and r.player_id = p.id), 'going')
  from ev
  join public.event_guests g on g.event_id = p_event_id and g.status = 'accepted'
  join public.players p on p.id = g.player_id
  where
    public._rc_is_org_staff(ev.org_id)
    or exists (select 1 from public.team_memberships tm
               where tm.team_id = ev.team_id and tm.user_id = auth.uid())
    or exists (select 1 from public.family_members fm
               join public.player_teams pt
                 on pt.player_id = fm.player_id and pt.status = 'active'
               where fm.user_id = auth.uid() and pt.team_id = ev.team_id)
  order by p.first_name;
$function$;

grant execute on function public.list_event_accepted_guests(uuid) to authenticated, service_role;
