// Verifies that a Hólmar duel stream points to an existing Twitch channel.
// The database alone decides when a verified duel becomes public.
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
const PUBLIC_KEY = keyFrom("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY");

function serviceHeaders(): Record<string, string> {
  const h: Record<string, string> = { "apikey": SERVICE_KEY, "Content-Type": "application/json" };
  if (!SERVICE_KEY.startsWith("sb_secret_")) h["Authorization"] = "Bearer " + SERVICE_KEY;
  return h;
}

async function rpc(name: string, body: unknown): Promise<any> {
  const res = await fetch(SUPABASE_URL + "/rest/v1/rpc/" + name, {
    method: "POST",
    headers: serviceHeaders(),
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(5000),
  });
  if (!res.ok) {
    const err = new Error("Database request failed") as Error & { status?: number };
    err.status = res.status;
    throw err;
  }
  return await res.json();
}

async function checkTwitch(channel: string): Promise<"verified" | "missing" | "unknown"> {
  try {
    const res = await fetch("https://gql.twitch.tv/gql", {
      method: "POST",
      headers: { "Client-ID": "kimne78kx3ncx6brgo4mv6wki5h1ko", "Content-Type": "application/json" },
      body: JSON.stringify({
        query: "query($login: String!) { user(login: $login) { login } }",
        variables: { login: channel },
      }),
      signal: AbortSignal.timeout(3000),
    });
    if (!res.ok) return "unknown";
    const data = await res.json();
    if (!data || (data.errors && (!Array.isArray(data.errors) || data.errors.length)) || !data.data) return "unknown";
    if (data.data.user === null) return "missing";
    if (typeof data.data.user?.login === "string" && data.data.user.login.toLowerCase() === channel) return "verified";
    return "unknown";
  } catch (_) {
    return "unknown";
  }
}

Deno.serve(async (req: Request) => {
  const origin = req.headers.get("Origin") ?? "";
  const allowed = origin === "https://glhf.is" || origin === "https://www.glhf.is" ||
    origin === "https://tolvuleikjasamfelag.github.io" ||
    /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(origin);
  const cors: Record<string, string> = {
    "Access-Control-Allow-Origin": allowed ? origin : "https://glhf.is",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" } });

  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  if (!SUPABASE_URL || !SERVICE_KEY) return json({ error: "Unavailable" }, 503);

  try {
    let body: any = {};
    try { body = await req.json(); } catch (_) { return json({ error: "Invalid request" }, 400); }
    const duelId = body?.duel_id ?? null;
    let userId: string | null = null;

    if (duelId !== null) {
      if (typeof duelId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(duelId)) {
        return json({ error: "Invalid duel" }, 400);
      }
      const auth = req.headers.get("Authorization") ?? "";
      if (!auth.startsWith("Bearer ")) return json({ error: "Unauthorized" }, 401);
      const userRes = await fetch(SUPABASE_URL + "/auth/v1/user", {
        headers: { "apikey": PUBLIC_KEY || SERVICE_KEY, "Authorization": auth },
        signal: AbortSignal.timeout(5000),
      });
      if (!userRes.ok) return json({ error: "Unauthorized" }, 401);
      const user = await userRes.json();
      if (!user?.id) return json({ error: "Unauthorized" }, 401);
      userId = user.id;
    }

    // Without a duel id, only already-due, unverified broadcasts are checked.
    const claims = await rpc("claim_duel_broadcast_checks", { p_duel_id: duelId, p_user_id: userId });
    const results = await Promise.all((claims ?? []).map(async (c: any) => {
      const verification = await checkTwitch(c.channel);
      await rpc("finish_duel_broadcast_check", {
        p_duel_id: c.duel_id,
        p_channel: c.channel,
        p_started_at: c.started_at,
        p_verification: verification,
      });
      return verification;
    }));
    return json(duelId !== null ? { verification: results[0] ?? null } : { ok: true });
  } catch (e) {
    const status = (e as any)?.status;
    return json({ error: status === 403 || status === 401 ? "Forbidden" : "Verification unavailable" },
      status === 403 || status === 401 ? 403 : 503);
  }
});
