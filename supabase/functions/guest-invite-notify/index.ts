// guest-invite-notify — emails a guest player's family when a coach calls
// them up for a game. White-label: the club name/brand comes from the
// event's organization, never the platform. Push + in-app are handled by
// the notification outbox; this is the email leg only.
//
// Invoked by invite_event_guest via pg_net with the shared
// X-Internal-Dispatch-Secret (same secret the drainer uses). Deploy with
// --no-verify-jwt. A missing RESEND key or no family email is a no-op, not
// an error — the invite itself never depends on this.
import { createClient } from 'jsr:@supabase/supabase-js@2';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const RESEND_KEY = Deno.env.get('RESEND_API_KEY');
const FROM_EMAIL = Deno.env.get('RESEND_FROM_EMAIL') || 'noreply@send.firefcapp.com';
const APP_URL = Deno.env.get('APP_BASE_URL') || 'https://firefcapp.com';

const supabase = createClient(SUPABASE_URL, SERVICE);
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { 'Content-Type': 'application/json' } });

const ctTime = (iso: string) =>
  new Date(iso).toLocaleString('en-US', { timeZone: 'America/Chicago', weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

let cachedSecret: string | null = null;
async function dispatchSecret(): Promise<string | null> {
  if (cachedSecret) return cachedSecret;
  const { data } = await supabase.rpc('get_internal_dispatch_secret');
  if (data) cachedSecret = data as string;
  return cachedSecret;
}

Deno.serve(async (req) => {
  try {
    const expected = await dispatchSecret();
    const got = req.headers.get('x-internal-dispatch-secret');
    if (!expected || got !== expected) return json({ ok: false, error: 'unauthorized' }, 401);
    if (!RESEND_KEY) return json({ ok: true, skipped: 'resend not configured' });

    const { event_id, player_id } = await req.json().catch(() => ({}));
    if (!event_id || !player_id) return json({ ok: false, error: 'event_id + player_id required' }, 400);

    const [{ data: ev }, { data: pl }, { data: g }] = await Promise.all([
      supabase.from('events').select('title,start_time,location_name,team_id,org_id').eq('id', event_id).maybeSingle(),
      supabase.from('players').select('first_name,last_name').eq('id', player_id).maybeSingle(),
      supabase.from('event_guests').select('expires_at').eq('event_id', event_id).eq('player_id', player_id).maybeSingle(),
    ]);
    if (!ev || !pl) return json({ ok: false, error: 'event or player not found' }, 404);

    const [{ data: team }, { data: org }] = await Promise.all([
      supabase.from('teams').select('name').eq('id', ev.team_id).maybeSingle(),
      ev.org_id ? supabase.from('organizations').select('display_name,name').eq('id', ev.org_id).maybeSingle() : Promise.resolve({ data: null }),
    ]);
    const club = (org?.display_name || org?.name || team?.name || 'Your club').trim();

    // Guest's family emails (registered guardians). Dedupe, drop blanks.
    const { data: fams } = await supabase.from('family_members').select('user_id').eq('player_id', player_id);
    const userIds = Array.from(new Set((fams || []).map((f: any) => f.user_id).filter(Boolean)));
    const { data: profs } = userIds.length
      ? await supabase.from('profiles').select('email').in('id', userIds)
      : { data: [] };
    const emails = Array.from(new Set(
      (profs || []).map((p: any) => p.email).filter((e: string | null) => e && e.includes('@'))
    ));
    if (emails.length === 0) return json({ ok: true, skipped: 'no family email on file' });

    const name = `${pl.first_name} ${pl.last_name || ''}`.trim();
    const when = ctTime(ev.start_time);
    const expires = g?.expires_at ? ctTime(g.expires_at) : null;
    const subject = `⚽ ${pl.first_name} is invited to guest — ${ev.title}`;
    const html = `<div style="font-family:-apple-system,Segoe UI,Roboto,Arial,sans-serif;max-width:560px;color:#111827;line-height:1.55">
      <p><b>${name}</b> has been invited to play as a <b>guest</b> for <b>${club}</b>:</p>
      <p style="font-size:16px;margin:8px 0"><b>${ev.title}</b><br>
        <span style="color:#6b7280">${when}${ev.location_name ? ' · ' + ev.location_name : ''}</span></p>
      <p>Please let the coach know if ${pl.first_name} can make it:</p>
      <p style="margin:16px 0"><a href="${APP_URL}/parent-dashboard?view=schedule"
        style="background:#0f1e3d;color:#fff;text-decoration:none;padding:11px 20px;border-radius:8px;font-weight:700;display:inline-block">Open the app to RSVP ⚽</a></p>
      ${expires ? `<p style="color:#b45309"><b>Please respond by ${expires} CT</b> — after that the spot opens back up.</p>` : ''}
      <p style="color:#9ca3af;font-size:12px">Guesting for this one game only — it doesn't change ${pl.first_name}'s home team.</p>
    </div>`;
    const text = `${name} is invited to guest for ${club}.\n${ev.title} — ${when}${ev.location_name ? ' · ' + ev.location_name : ''}\n`
      + `Open the app to RSVP: ${APP_URL}/parent-dashboard?view=schedule\n`
      + (expires ? `Please respond by ${expires} CT — after that the spot opens back up.\n` : '')
      + `Guesting for this one game only; it doesn't change ${pl.first_name}'s home team.`;

    const r = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { 'Authorization': `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ from: `${club} <${FROM_EMAIL}>`, to: emails, subject, html, text }),
    });
    return json({ ok: r.ok, recipients: emails.length, status: r.status, body: r.ok ? undefined : await r.text().catch(() => '') });
  } catch (e) {
    return json({ ok: false, error: String(e) }, 500);
  }
});
