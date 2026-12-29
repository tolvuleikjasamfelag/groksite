#!/usr/bin/env python3
"""Zero-dependency live stream scanner for Tölvuleikjasamfélagið Hub.

Reads streamers.json, checks which enabled Twitch, YouTube and other (e.g. Kick) channels are
currently live (priority twitch > youtube > other, one entry per streamer), and writes live.json only when the live list changes (or
when --force is passed).
"""

import argparse
import datetime
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STREAMERS_PATH = ROOT / "streamers.json"
LIVE_PATH = ROOT / "live.json"

USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
TWITCH_PUBLIC_CLIENT_ID = "kimne78kx3ncx6brgo4mv6wki5h1ko"


def http_request(url, method="GET", headers=None, data=None, timeout=15):
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("User-Agent", USER_AGENT)
    if headers:
        for k, v in headers.items():
            req.add_header(k, v)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="replace")


def check_twitch_helix(handles, client_id, client_secret):
    """Query official Twitch Helix API when credentials are provided."""
    token_body = urllib.parse.urlencode(
        {
            "client_id": client_id,
            "client_secret": client_secret,
            "grant_type": "client_credentials",
        }
    ).encode("utf-8")
    token_resp = json.loads(
        http_request(
            "https://id.twitch.tv/oauth2/token",
            method="POST",
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            data=token_body,
        )
    )
    access_token = token_resp["access_token"]
    results = {}
    for i in range(0, len(handles), 100):
        batch = handles[i : i + 100]
        qs = urllib.parse.urlencode([("user_login", h.lower()) for h in batch])
        raw = http_request(
            f"https://api.twitch.tv/helix/streams?{qs}",
            headers={
                "Client-ID": client_id,
                "Authorization": f"Bearer {access_token}",
            },
        )
        payload = json.loads(raw)
        for item in payload.get("data", []):
            if item.get("type") == "live":
                login = (item.get("user_login") or "").lower()
                results[login] = {
                    "title": item.get("title") or "",
                    "game": item.get("game_name") or "",
                    "viewers": item.get("viewer_count"),
                    "video_id": None,
                }
    return results


def check_twitch_gql(handles):
    """Query Twitch public web GQL endpoint for live stream status."""
    if not handles:
        return {}
    if len(handles) > 30:
        merged = {}
        for i in range(0, len(handles), 30):
            merged.update(check_twitch_gql(handles[i:i + 30]))
        return merged
    query = (
        "query($login: String!) {"
        "  user(login: $login) {"
        "    login"
        "    stream { id title viewersCount type game { name } }"
        "  }"
        "}"
    )
    payload = [
        {"query": query, "variables": {"login": h.lower()}} for h in handles
    ]
    raw = http_request(
        "https://gql.twitch.tv/gql",
        method="POST",
        headers={
            "Client-ID": TWITCH_PUBLIC_CLIENT_ID,
            "Content-Type": "application/json",
        },
        data=json.dumps(payload).encode("utf-8"),
    )
    data = json.loads(raw)
    results = {}
    if isinstance(data, list):
        for entry in data:
            user = ((entry or {}).get("data") or {}).get("user")
            if not user:
                continue
            stream = user.get("stream")
            if stream and stream.get("id") and (stream.get("type") in (None, "live")):
                login = (user.get("login") or "").lower()
                game_obj = stream.get("game") or {}
                results[login] = {
                    "title": stream.get("title") or "",
                    "game": game_obj.get("name") or "",
                    "viewers": stream.get("viewersCount"),
                    "video_id": None,
                }
    return results


def check_twitch_html_fallback(handle):
    """Fallback HTML check for a single Twitch handle."""
    try:
        html = http_request(f"https://www.twitch.tv/{urllib.parse.quote(handle)}")
        if '"isLiveBroadcast":true' in html:
            title_m = re.search(r'"description":"([^"]+)"', html)
            return {
                "title": title_m.group(1) if title_m else "",
                "game": "",
                "viewers": None,
                "video_id": None,
            }
    except Exception as exc:
        print(f"[warn] Twitch fallback failed for {handle}: {exc}", file=sys.stderr)
    return None


def extract_json_object(text, marker):
    """Extract a balanced JSON object starting after marker in HTML."""
    idx = text.find(marker)
    if idx < 0:
        return None
    start = text.find("{", idx + len(marker))
    if start < 0:
        return None
    depth = 0
    in_str = False
    escaped = False
    for i in range(start, len(text)):
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    try:
                        return json.loads(text[start : i + 1])
                    except json.JSONDecodeError:
                        return None
    return None


YT_UNKNOWN = "unknown"  # sentinel: YouTube fetch blocked/ambiguous, status not confirmed


def _yt_log(handle, msg):
    print(f"[youtube] {handle}: {msg}", file=sys.stderr)


def _yt_oembed_title(video_id):
    try:
        url = ("https://www.youtube.com/oembed?format=json&url="
               + urllib.parse.quote(f"https://www.youtube.com/watch?v={video_id}", safe=""))
        return (json.loads(http_request(url, timeout=10)).get("title") or "")
    except Exception:
        return ""


def _yt_streams_fallback(handle, clean):
    """Channel /streams tab (a browse page, usually served to datacenter IPs):
    a video with a LIVE time-status overlay means the channel is live now."""
    base = "channel/" + clean if (clean.startswith("UC") and len(clean) == 24) else "@" + clean
    try:
        html = http_request(f"https://www.youtube.com/{urllib.parse.quote(base, safe='/@')}/streams", headers={
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
            "Cookie": "CONSENT=YES+cb.20210328-17-p0.en+FX+667; SOCS=CAI",
        })
    except Exception as exc:
        _yt_log(handle, f"/streams fetch error ({exc}) -> unknown")
        return YT_UNKNOWN
    data = extract_json_object(html, "ytInitialData =") or extract_json_object(html, 'window["ytInitialData"] =')
    if not isinstance(data, dict):
        _yt_log(handle, f"/streams unparseable ({len(html)} bytes) -> unknown")
        return YT_UNKNOWN
    found = []

    def walk(o):
        if isinstance(o, dict):
            vr = o.get("videoRenderer")
            if isinstance(vr, dict) and vr.get("videoId"):
                blob = json.dumps(vr)
                if '"style": "LIVE"' in blob or "BADGE_STYLE_TYPE_LIVE_NOW" in blob:
                    found.append(vr)
            lv = o.get("lockupViewModel")
            if isinstance(lv, dict) and lv.get("contentId"):
                blob = json.dumps(lv)
                if "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE" in blob:
                    t = (((lv.get("metadata") or {}).get("lockupMetadataViewModel") or {}).get("title") or {}).get("content") or ""
                    m = re.search(r'"content": "([\d,\.]+) watching"', blob)
                    found.append({"videoId": lv["contentId"], "title": {"runs": [{"text": t}]},
                                  "viewCountText": {"runs": [{"text": m.group(1) if m else ""}]}})
            for v in o.values():
                walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)
    walk(data)
    if not found:
        _yt_log(handle, "/streams: no LIVE video -> offline")
        return None
    vr = found[0]
    vid = vr["videoId"]
    title = "".join(r.get("text", "") for r in ((vr.get("title") or {}).get("runs") or []))
    viewers = None
    vc = "".join(r.get("text", "") for r in ((vr.get("viewCountText") or {}).get("runs") or []))
    d = re.sub(r"[^\d]", "", vc)
    if d:
        viewers = int(d)
    _yt_log(handle, f"/streams: LIVE {vid} -> live")
    return {"title": title or _yt_oembed_title(vid), "game": "", "viewers": viewers, "video_id": vid}


def check_youtube_live(handle):
    """Check if a YouTube channel (@handle or UC... id) is live.

    Returns a dict when live, None when definitively offline, or YT_UNKNOWN when
    YouTube returned an error / consent wall / bot page so status can't be confirmed."""
    clean = handle.strip().lstrip("@")
    if clean.startswith("UC") and len(clean) == 24:
        url = f"https://www.youtube.com/channel/{urllib.parse.quote(clean)}/live"
    else:
        url = f"https://www.youtube.com/@{urllib.parse.quote(clean)}/live"

    try:
        html = http_request(url, headers={
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
            "Cookie": "CONSENT=YES+cb.20210328-17-p0.en+FX+667; SOCS=CAI",
        })
    except Exception as exc:
        _yt_log(handle, f"fetch error ({exc}) -> unknown")
        return YT_UNKNOWN
    if not html or len(html) < 2000:
        _yt_log(handle, f"empty/tiny body ({len(html or '')} bytes) -> unknown")
        return YT_UNKNOWN
    low = html[:20000].lower()
    if "consent.youtube.com" in low or "unusual traffic" in low or "/sorry/" in low or "confirm you" in low and "not a bot" in low:
        _yt_log(handle, "consent/bot-check page -> unknown")
        return YT_UNKNOWN

    player = None
    for marker in ("ytInitialPlayerResponse =", 'window["ytInitialPlayerResponse"] =', "ytInitialPlayerResponse="):
        player = extract_json_object(html, marker)
        if isinstance(player, dict):
            break

    canon = re.search(r'<link rel="canonical" href="https://www\.youtube\.com/watch\?v=([A-Za-z0-9_-]{11})"', html)
    vid = None
    title = ""
    if isinstance(player, dict) and player.get("videoDetails"):
        vd = player.get("videoDetails") or {}
        micro = (player.get("microformat") or {}).get("playerMicroformatRenderer") or {}
        bc = micro.get("liveBroadcastDetails") or {}
        live = (bc.get("isLiveNow") is True or vd.get("isLive") is True)
        if not live or bc.get("endTimestamp") or vd.get("isUpcoming") is True:
            _yt_log(handle, f"player JSON says not live (video {vd.get('videoId')}, status {(player.get('playabilityStatus') or {}).get('status')}, {len(html)} bytes) -> offline")
            return None  # confirmed offline/ended/upcoming
        vid = vd.get("videoId")
        title = vd.get("title") or ""
        if not vid:
            _yt_log(handle, "player live but no videoId -> unknown")
            return YT_UNKNOWN
    elif isinstance(player, dict) and not canon:
        ps = player.get("playabilityStatus") or {}
        _yt_log(handle, f"player JSON without videoDetails (status {ps.get('status')}: {str(ps.get('reason') or '')[:80]}) -> trying /streams")
        return _yt_streams_fallback(handle, clean)
    elif canon:
        live_sig = ('"isLive":true' in html or '"isLiveNow":true' in html or "hqdefault_live.jpg" in html)
        if not live_sig or '"endTimestamp"' in html or '"isUpcoming":true' in html:
            _yt_log(handle, f"no player JSON; canonical {canon.group(1)} not live -> offline")
            return None
        vid = canon.group(1)
        _yt_log(handle, f"no player JSON; live via HTML fallback ({vid})")
    else:
        # Channel page without a live video (normal offline) carries channel metadata.
        if ('"channelId"' in html or "og:url" in html or '"externalId"' in html):
            _yt_log(handle, f"channel page without live video ({len(html)} bytes, player={'yes' if isinstance(player, dict) else 'no'}) -> offline")
            return None
        _yt_log(handle, "no metadata on /live -> trying /streams")
        r = _yt_streams_fallback(handle, clean)
        if r is not YT_UNKNOWN:
            return r
        _yt_log(handle, f"unparseable page ({len(html)} bytes, no channel/video metadata) -> unknown")
        return YT_UNKNOWN

    if not title:
        title = _yt_oembed_title(vid)
    viewers = None
    vc = re.search(r'"viewCount":\{"videoViewCountRenderer":\{"viewCount":\{"runs":\[\{"text":"([\d,\.]+)"\}', html)
    if vc:
        d = re.sub(r"[^\d]", "", vc.group(1))
        viewers = int(d) if d else None
    return {"title": title, "game": "", "viewers": viewers, "video_id": vid}


PLATFORM_PRIORITY = {"twitch": 0, "youtube": 1}
OTHER_PRIORITY = 2
PLATFORM_LABELS = {"twitch": "Twitch", "youtube": "YouTube", "kick": "Kick"}


def platform_rank(platform):
    return PLATFORM_PRIORITY.get((platform or "").lower(), OTHER_PRIORITY)


def default_url(platform, handle):
    h = handle.lstrip("@")
    if platform == "twitch":
        return f"https://www.twitch.tv/{h}"
    if platform == "youtube":
        return f"https://www.youtube.com/@{h}"
    if platform == "kick":
        return f"https://kick.com/{h}"
    return ""


def streamer_channels(s):
    """Normalize single platform/handle and/or channels[] into a deduped, priority-sorted list."""
    raw = []
    if s.get("platform") and s.get("handle"):
        raw.append({"platform": s.get("platform"), "handle": s.get("handle"), "url": s.get("url")})
    for c in s.get("channels") or []:
        if isinstance(c, dict):
            raw.append(c)
    out, seen = [], set()
    for c in raw:
        platform = str(c.get("platform") or "").strip().lower()
        handle = str(c.get("handle") or "").strip()
        if not platform or not handle:
            continue
        key = (platform, handle.lstrip("@").lower())
        if key in seen:
            continue
        seen.add(key)
        out.append({"platform": platform, "handle": handle, "url": c.get("url") or default_url(platform, handle)})
    out.sort(key=lambda c: platform_rank(c["platform"]))
    return out


def check_kick_live(handle):
    """Check a Kick channel via its public API (best effort)."""
    slug = handle.strip().lstrip("@").lower()
    try:
        data = json.loads(http_request(
            f"https://kick.com/api/v2/channels/{urllib.parse.quote(slug)}",
            headers={"Accept": "application/json"},
        ))
    except Exception as exc:
        print(f"[warn] Kick check failed for {handle}: {exc}", file=sys.stderr)
        return None
    ls = (data or {}).get("livestream") if isinstance(data, dict) else None
    if not ls or not ls.get("is_live", True):
        return None
    cats = ls.get("categories") or []
    thumb = (ls.get("thumbnail") or {}).get("url") if isinstance(ls.get("thumbnail"), dict) else None
    return {
        "title": ls.get("session_title") or "",
        "game": (cats[0] or {}).get("name", "") if cats else "",
        "viewers": ls.get("viewer_count"),
        "video_id": None,
        "thumbnail": thumb,
    }


def check_twitch_many(handles):
    if not handles:
        return {}
    client_id = os.environ.get("TWITCH_CLIENT_ID", "").strip()
    client_secret = os.environ.get("TWITCH_CLIENT_SECRET", "").strip()
    if client_id and client_secret:
        try:
            return check_twitch_helix(handles, client_id, client_secret)
        except Exception as exc:
            print(f"[warn] Twitch Helix failed, falling back to GQL: {exc}", file=sys.stderr)
    try:
        return check_twitch_gql(handles)
    except Exception as exc:
        print(f"[warn] Twitch GQL failed, falling back to HTML: {exc}", file=sys.stderr)
    res = {}
    for h in handles:
        r = check_twitch_html_fallback(h)
        if r:
            res[h.lower()] = r
    return res


def check_single(platform, handle):
    if platform == "youtube":
        return check_youtube_live(handle)
    if platform == "kick":
        return check_kick_live(handle)
    if platform == "twitch":
        return check_twitch_many([handle]).get(handle.lower())
    print(f"[info] No live checker for platform '{platform}' ({handle}); skipping.", file=sys.stderr)
    return None


def build_entry(s, ch, info):
    platform, handle = ch["platform"], ch["handle"]
    if platform == "twitch":
        thumb = f"https://static-cdn.jtvnw.net/previews-ttv/live_user_{handle.lower()}-1280x720.jpg"
    elif platform == "youtube":
        thumb = f"https://i.ytimg.com/vi/{info.get('video_id')}/hqdefault.jpg" if info.get("video_id") else None
    else:
        thumb = info.get("thumbnail")
    entry = {
        "name": s.get("name") or handle,
        "platform": platform,
        "handle": handle,
        "url": ch["url"],
        "title": info.get("title") or "",
        "game": info.get("game") or "",
        "viewers": info.get("viewers"),
        "video_id": info.get("video_id"),
        "thumbnail": thumb,
    }
    if s.get("declared") is True:
        entry["declared"] = True
    return entry


PRESERVE_MINUTES = 60


def _parse_ts(v):
    try:
        return datetime.datetime.strptime(v, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    except Exception:
        return None


def scan_streamers(streamers, twitch_checker=None, single_checker=None, previous=None, now=None):
    """Each streamer appears at most once, on their highest-priority live platform
    (twitch > youtube > other). Lower-priority platforms are not checked once live."""
    twitch_checker = twitch_checker or check_twitch_many
    single_checker = single_checker or check_single
    enabled = [(s, streamer_channels(s)) for s in streamers
               if isinstance(s, dict) and s.get("enabled", True) is not False]
    # Tier 0: batch all Twitch handles in one request.
    tw_handles = [c["handle"] for _, chs in enabled for c in chs if c["platform"] == "twitch"]
    twitch_live = twitch_checker(tw_handles) if tw_handles else {}
    live_list = []
    for s, chs in enabled:
        for ch in chs:
            if ch["platform"] == "twitch":
                info = twitch_live.get(ch["handle"].lower())
            else:
                info = single_checker(ch["platform"], ch["handle"])
            if info == YT_UNKNOWN:
                prev = (previous or {}).get((ch["platform"], ch["handle"].lower()))
                ts = _parse_ts((prev or {}).get("confirmed_at") or "")
                if prev and ts and now and (now - ts).total_seconds() <= PRESERVE_MINUTES * 60:
                    print(f"[youtube] {ch['handle']}: keeping previous live entry (confirmed {prev['confirmed_at']})", file=sys.stderr)
                    live_list.append(prev)
                    break
                continue
            if info:
                e = build_entry(s, ch, info)
                e["confirmed_at"] = now.strftime("%Y-%m-%dT%H:%M:%SZ") if now else None
                live_list.append(e)
                break  # highest-priority live platform wins; stop checking this streamer
    live_list.sort(key=lambda e: (
        platform_rank(e["platform"]),
        -(e["viewers"] if isinstance(e.get("viewers"), int) else 0),
        (e["name"] or "").lower(),
    ))
    return live_list


def load_streamers(data):
    if isinstance(data, dict):
        data = data.get("streamers") or []
    return data if isinstance(data, list) else []


DECLARED_RPC = "https://komltxfbsthnumxknkbe.supabase.co/rest/v1/rpc/get_declared_streamers"
SUPABASE_PUBLISHABLE_KEY = "sb_publishable_qfxcxJT3nzZcxWveIxucDw_eJddVDAL"


def with_declared_streamers(streamers):
    """Add members who opted in as streamers to the live scan only. No history is kept here."""
    try:
        rows = json.loads(http_request(
            DECLARED_RPC, method="POST", data=b"{}", timeout=10,
            headers={"apikey": SUPABASE_PUBLISHABLE_KEY, "Content-Type": "application/json"},
        ))
    except Exception as exc:
        print(f"[warn] Could not load opted-in streamers: {exc}", file=sys.stderr)
        return streamers
    if not isinstance(rows, list):
        return streamers
    known = {c["handle"].lower() for s in streamers if isinstance(s, dict)
             for c in streamer_channels(s) if c["platform"] == "twitch"}
    extra = []
    for row in rows:
        h = str((row or {}).get("handle") or "").lower() if isinstance(row, dict) else ""
        if not re.fullmatch(r"[a-z0-9_]{1,25}", h) or h in known:
            continue
        known.add(h)
        extra.append({"name": str(row.get("display_name") or h)[:60], "platform": "twitch",
                      "handle": h, "url": default_url("twitch", h), "declared": True})
    return list(streamers) + extra


def main():
    parser = argparse.ArgumentParser(description="Scan Icelandic streamers for live status.")
    parser.add_argument("--force", action="store_true", help="Write live.json even if live list is unchanged.")
    args = parser.parse_args()

    if not STREAMERS_PATH.exists():
        print(f"Missing {STREAMERS_PATH}", file=sys.stderr)
        return 1

    streamers = load_streamers(json.loads(STREAMERS_PATH.read_text(encoding="utf-8")))
    streamers = with_declared_streamers(streamers)
    now = datetime.datetime.now(datetime.timezone.utc)

    existing_live = None
    existing_updated = None
    if LIVE_PATH.exists():
        try:
            existing_data = json.loads(LIVE_PATH.read_text(encoding="utf-8"))
            existing_live = existing_data.get("live")
            existing_updated = existing_data.get("updated_at")
        except Exception:
            existing_live = None
    previous = {}
    for e in existing_live or []:
        if isinstance(e, dict) and e.get("platform") and e.get("handle"):
            e = dict(e)
            e.setdefault("confirmed_at", existing_updated)  # older live.json without confirmed_at
            previous[(e["platform"], e["handle"].lower())] = e

    live_list = scan_streamers(streamers, previous=previous, now=now)

    def strip(lst):
        return [{k: v for k, v in e.items() if k != "confirmed_at"} for e in (lst or [])]

    # Refresh confirmed_at at most every 20 min so the 60-min preserve window stays valid
    # without committing on every run.
    stale_confirm = any(
        (lambda t: t is None or (now - t).total_seconds() > 20 * 60)(_parse_ts(e.get("confirmed_at") or ""))
        for e in (existing_live or []) if isinstance(e, dict)
    )
    if not args.force and strip(existing_live) == strip(live_list) and not (live_list and stale_confirm):
        print(f"No live changes ({len(live_list)} live). Leaving live.json untouched.")
        return 0

    now_iso = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    output = {
        "updated_at": now_iso,
        "live": live_list,
    }
    LIVE_PATH.write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Updated live.json ({len(live_list)} live) at {now_iso}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
