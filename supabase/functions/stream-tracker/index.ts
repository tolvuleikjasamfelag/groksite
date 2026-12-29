// Records streams of opted-in members. Callers only trigger a run; all data is read
// by this function from Twitch, and the database allows at most one run per 10 minutes.
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";

function keyFrom(name: string, fallback: string): string {
  try {
    const raw = Deno.env.get(name);
    if (raw) {
      const parsed = JSON.parse(raw);
      if (parsed?.default) return parsed.default;
    }
  } catch (_) { /* use legacy key */ }
  return Deno.env.get(fallback) ?? "";
}

const SERVICE_KEY = keyFrom("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY");

function serviceHeaders(): Record<string, string> {
  const h: Record<string, string> = { "apikey": SERVICE_KEY, "Content-Type": "application/json" };
  if (!SERVICE_KEY.startsWith("sb_secret_")) h["Authorization"] = "Bearer " + SERVICE_KEY;
  return h;
}

async function rpc(name: string, body: unknown, timeout = 8000): Promise<any> {
  const res = await fetch(SUPABASE_URL + "/rest/v1/rpc/" + name, {
    method: "POST",
    headers: serviceHeaders(),
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(timeout),
  });
  if (!res.ok) {
    const err = new Error("Database request failed") as Error & { status?: number };
    err.status = res.status;
    throw err;
  }
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

async function twitch(body: unknown, timeout = 6000): Promise<any> {
  const res = await fetch("https://gql.twitch.tv/gql", {
    method: "POST",
    headers: { "Client-ID": "kimne78kx3ncx6brgo4mv6wki5h1ko", "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(timeout),
  });
  if (!res.ok) throw new Error("Twitch unavailable");
  return await res.json();
}

const QUERY = "query($id: ID!) { user(id: $id) { id login" +
  " stream { id createdAt type game { id name } }" +
  " lastBroadcast { startedAt }" +
  " videos(first: 4, type: ARCHIVE, sort: TIME) { edges { node { id recordedAt lengthSeconds status game { id name } } } } } }";

const iso = (v: unknown) => {
  const t = typeof v === "string" ? Date.parse(v) : NaN;
  return Number.isFinite(t) ? new Date(t).toISOString() : null;
};
const game = (g: any) => ({
  game: g?.name ? String(g.name).slice(0, 80) : "",
  game_id: g?.id && /^[0-9]{1,20}$/.test(String(g.id)) ? String(g.id) : "",
});

function observe(member: any, entry: any): any | null {
  if (!entry?.data || (Array.isArray(entry.errors) && entry.errors.length)) return null;
  const u = entry.data.user;
  if (!u || String(u.id) !== String(member.platform_user_id) || typeof u.login !== "string") return null;
  const s = u.stream;
  let live: any = null;
  if (s?.id && (s.type == null || s.type === "live")) {
    live = { id: String(s.id), start: iso(s.createdAt) ?? new Date().toISOString(), ...game(s.game) };
  }
  const vods: any[] = [];
  for (const edge of u.videos?.edges ?? []) {
    const n = edge?.node;
    const start = iso(n?.recordedAt);
    if (!n?.id || n.status !== "RECORDED" || !start || !(n.lengthSeconds > 0)) continue;
    vods.push({ id: String(n.id), start, end: new Date(Date.parse(start) + n.lengthSeconds * 1000).toISOString(), ...game(n.game) });
  }
  return { user_id: member.user_id, handle: u.login.toLowerCase(), live, last_broadcast: iso(u.lastBroadcast?.startedAt), vods };
}

Deno.serve(async (req: Request) => {
  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  if (!SUPABASE_URL || !SERVICE_KEY) return json({ error: "Unavailable" }, 503);
  try {
    const run = await rpc("begin_stream_tracking_run", {});
    if (!run?.run) return json({ ok: true, skipped: "throttled" });
    const members: any[] = Array.isArray(run.streamers) ? run.streamers : [];
    const observations: any[] = [];
    for (let i = 0; i < members.length; i += 25) {
      const batch = members.slice(i, i + 25);
      try {
        const data = await twitch(batch.map((m) => ({ query: QUERY, variables: { id: String(m.platform_user_id) } })), 15000);
        if (!Array.isArray(data) || data.length !== batch.length) continue;
        batch.forEach((m, k) => { const o = observe(m, data[k]); if (o) observations.push(o); });
      } catch (_) { /* skip this batch; nothing is closed on a failed lookup */ }
    }
    const recorded = observations.length
      ? await rpc("record_stream_observations", { p_observations: observations }, 20000) : 0;
    return json({ ok: true, streamers: members.length, recorded });
  } catch (_) {
    return json({ error: "Tracking unavailable" }, 503);
  }
});
