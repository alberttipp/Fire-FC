import React, { useState, useEffect, useCallback } from 'react';
import { supabase } from '../../supabaseClient';
import { useToast } from '../Toast';
import { UserPlus, Check, X, Clock } from 'lucide-react';

// Family-facing guest call-up. When a coach invites a player from this club
// to guest in a game, the player's parents see this card (plus push + email)
// and accept / decline here. respond_event_guest writes the RSVP + notifies
// the coach; unanswered invites auto-expire server-side. Renders nothing when
// there are no pending invites.
const fmt = (iso) =>
    new Date(iso).toLocaleString('en-US', { timeZone: 'America/Chicago', weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

const GuestInviteBanner = () => {
    const toast = useToast();
    const [invites, setInvites] = useState([]);
    const [busy, setBusy] = useState(null); // `${event_id}:${player_id}` while responding

    const load = useCallback(async () => {
        const { data, error } = await supabase.rpc('list_my_guest_invites');
        if (!error) setInvites(data || []);
    }, []);

    useEffect(() => { load(); }, [load]);

    const respond = async (inv, accept) => {
        const key = `${inv.event_id}:${inv.player_id}`;
        setBusy(key);
        const { error } = await supabase.rpc('respond_event_guest', {
            p_event_id: inv.event_id, p_player_id: inv.player_id, p_accept: accept,
        });
        setBusy(null);
        if (error) { toast?.error(error.message || 'Could not send your response.'); return; }
        toast?.success(accept ? `${inv.player_name.split(' ')[0]} is in — see you there! ⚽` : 'Thanks for letting the coach know.');
        setInvites((prev) => prev.filter((i) => !(i.event_id === inv.event_id && i.player_id === inv.player_id)));
    };

    if (invites.length === 0) return null;

    return (
        <div className="space-y-3 mb-5">
            {invites.map((inv) => {
                const key = `${inv.event_id}:${inv.player_id}`;
                return (
                    <div key={key} className="rounded-xl border border-brand-gold/40 bg-brand-gold/10 p-4">
                        <div className="flex items-center gap-2 mb-1">
                            <UserPlus className="w-5 h-5 text-brand-gold shrink-0" />
                            <h4 className="text-white font-bold">⚽ Guest invite for {inv.player_name}</h4>
                        </div>
                        <p className="text-gray-200 text-sm">
                            <span className="font-semibold">{inv.title}</span>
                            {inv.team_name ? <span className="text-gray-400"> · {inv.team_name}</span> : null}
                        </p>
                        <p className="text-gray-400 text-sm">
                            {fmt(inv.start_time)}{inv.location_name ? ` · ${inv.location_name}` : ''}
                        </p>
                        {inv.expires_at && (
                            <p className="text-amber-300/90 text-xs mt-1 flex items-center gap-1">
                                <Clock className="w-3.5 h-3.5" /> Please respond by {fmt(inv.expires_at)} CT
                            </p>
                        )}
                        <div className="flex gap-2 mt-3">
                            <button
                                onClick={() => respond(inv, true)}
                                disabled={busy === key}
                                className="flex-1 py-2.5 rounded-lg bg-brand-green text-white text-sm font-bold flex items-center justify-center gap-2 hover:brightness-110 disabled:opacity-50"
                            >
                                <Check className="w-4 h-4" /> Yes, we'll be there
                            </button>
                            <button
                                onClick={() => respond(inv, false)}
                                disabled={busy === key}
                                className="flex-1 py-2.5 rounded-lg border border-white/15 text-gray-200 text-sm font-bold flex items-center justify-center gap-2 hover:bg-white/5 disabled:opacity-50"
                            >
                                <X className="w-4 h-4" /> Can't make it
                            </button>
                        </div>
                    </div>
                );
            })}
        </div>
    );
};

export default GuestInviteBanner;
