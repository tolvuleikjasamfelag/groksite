// Confirms a member owns a Twitch channel by finding their one-time code on it.
// Also lets staff add an Icelandic game by its exact Twitch category.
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

const PUBLIC_KEY = keyFrom("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY");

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
    const auth = req.headers.get("Authorization") ?? "";
    if (!auth.startsWith("Bearer ")) return json({ error: "Unauthorized" }, 401);
    const userRes = await fetch(SUPABASE_URL + "/auth/v1/user", {
      headers: { "apikey": PUBLIC_KEY || SERVICE_KEY, "Authorization": auth },
      signal: AbortSignal.timeout(5000),
    });
    if (!userRes.ok) return json({ error: "Unauthorized" }, 401);
    const user = await userRes.json();
    if (!user?.id) return json({ error: "Unauthorized" }, 401);

    let body: any = {};
    try { body = await req.json(); } catch (_) { body = {}; }

    if (body?.action === "add_game") {
      const name = typeof body.name === "string" ? body.name.trim() : "";
      if (!name || name.length > 120) return json({ result: "invalid" });
      const roleRes = await fetch(SUPABASE_URL + "/rest/v1/rpc/get_my_role", {
        method: "POST",
        headers: { "apikey": PUBLIC_KEY || SERVICE_KEY, "Authorization": auth, "Content-Type": "application/json" },
        body: "{}",
        signal: AbortSignal.timeout(5000),
      });
      const role = roleRes.ok ? await roleRes.json() : null;
      if (!["master", "moderator", "developer"].includes(role)) return json({ error: "Forbidden" }, 403);
      let game: any = null;
      let suggestions: string[] = [];
      try {
        const data = await twitch({
          query: "query($n: String!) { game(name: $n) { id name } searchCategories(query: $n, first: 5) { edges { node { name } } } }",
          variables: { n: name },
        });
        if (!data?.data || data.errors?.length) return json({ result: "unavailable" });
        game = data.data.game;
        suggestions = (data.data.searchCategories?.edges ?? []).map((e: any) => String(e?.node?.name ?? "")).filter(Boolean);
      } catch (_) { return json({ result: "unavailable" }); }
      if (!game?.id || !game?.name) return json({ result: "not_found", suggestions });
      await rpc("add_icelandic_game", { p_staff_id: user.id, p_game_id: String(game.id), p_name: String(game.name) });
      return json({ result: "added", name: String(game.name) });
    }

    // The channel and code always come from the stored claim, never from the browser.
    const claims = await rpc("claim_streamer_check", { p_user_id: user.id });
    const claim = Array.isArray(claims) ? claims[0] : null;
    if (!claim) return json({ result: "wait" });

    let tu: any;
    try {
      const data = await twitch({
        query: "query($login: String!) { user(login: $login) { id login description broadcastSettings { title } stream { title } } }",
        variables: { login: claim.channel },
      });
      if (!data?.data || data.errors?.length) return json({ result: "unavailable" });
      tu = data.data.user;
    } catch (_) { return json({ result: "unavailable" }); }

    if (tu === null) return json({ result: "missing" });
    if (!tu?.id || String(tu.login ?? "").toLowerCase() !== claim.channel) return json({ result: "unavailable" });
    const texts = [tu.description, tu.broadcastSettings?.title, tu.stream?.title]
      .filter((t) => typeof t === "string").map((t: string) => t.toUpperCase());
    const code = String(claim.code).toUpperCase();
    const found = texts.some((t: string) => new RegExp("(^|[^A-Z0-9])" + code + "($|[^A-Z0-9])").test(t));
    if (!found) return json({ result: "code_missing" });

    const result = await rpc("finish_streamer_claim", {
      p_user_id: user.id, p_channel: claim.channel, p_code: claim.code, p_platform_user_id: String(tu.id),
    });
    return json({ result });
  } catch (e) {
    const status = (e as any)?.status;
    return json({ error: status === 403 || status === 401 ? "Forbidden" : "Verification unavailable" },
      status === 403 || status === 401 ? 403 : 503);
  }
});
