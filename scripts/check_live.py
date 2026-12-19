#!/usr/bin/env python3
"""Zero-dependency live stream scanner for Tölvuleikjasamfélagið Hub.

Reads streamers.json, checks which enabled Twitch and YouTube channels are
currently live, and writes live.json only when the live list changes (or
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


def check_youtube_live(handle):
    """Check if a YouTube channel (@handle or UC... channel ID) is live right now."""
    clean = handle.strip().lstrip("@")
    if clean.startswith("UC") and len(clean) == 24:
        url = f"https://www.youtube.com/channel/{urllib.parse.quote(clean)}/live"
    else:
        url = f"https://www.youtube.com/@{urllib.parse.quote(clean)}/live"

    try:
        html = http_request(
            url,
            headers={
                "Accept-Language": "en-US,en;q=0.9",
                "Cookie": "CONSENT=YES+cb.20210328-17-p0.en+FX+667; SOCS=CAI",
            },
        )
    except Exception as exc:
        print(f"[warn] YouTube fetch failed for {handle}: {exc}", file=sys.stderr)
        return None

    player = extract_json_object(html, "ytInitialPlayerResponse =")
    if not isinstance(player, dict):
        return None

    video_details = player.get("videoDetails") or {}
    micro = (player.get("microformat") or {}).get("playerMicroformatRenderer") or {}
    broadcast = micro.get("liveBroadcastDetails") or {}

    is_live_now = broadcast.get("isLiveNow") is True
    has_ended = bool(broadcast.get("endTimestamp"))
    is_live_flag = video_details.get("isLive") is True
    is_upcoming = video_details.get("isUpcoming") is True

    if not ((is_live_now or is_live_flag) and not has_ended and not is_upcoming):
        return None

    video_id = video_details.get("videoId")
    if not video_id:
        return None

    title = video_details.get("title") or ""
    viewers = None
    # Try to parse concurrent viewers from initial data if present
    vc_match = re.search(
        r'"viewCount":\{"videoViewCountRenderer":\{"viewCount":\{"runs":\[\{"text":"([\d,\.]+)"\}',
        html,
    )
    if vc_match:
        digits = re.sub(r"[^\d]", "", vc_match.group(1))
        if digits.isdigit():
            viewers = int(digits)

    return {
        "title": title,
        "game": "",
        "viewers": viewers,
        "video_id": video_id,
    }


def scan_streamers(streamers):
    enabled = [s for s in streamers if s.get("enabled", True) is not False]
    twitch_entries = [s for s in enabled if (s.get("platform") or "").lower() == "twitch"]
    youtube_entries = [s for s in enabled if (s.get("platform") or "").lower() == "youtube"]

    twitch_live = {}
    if twitch_entries:
        handles = [s["handle"] for s in twitch_entries if s.get("handle")]
        client_id = os.environ.get("TWITCH_CLIENT_ID", "").strip()
        client_secret = os.environ.get("TWITCH_CLIENT_SECRET", "").strip()
        if client_id and client_secret:
            try:
                twitch_live = check_twitch_helix(handles, client_id, client_secret)
            except Exception as exc:
                print(f"[warn] Twitch Helix failed, falling back to GQL: {exc}", file=sys.stderr)
                twitch_live = check_twitch_gql(handles)
        else:
            try:
                twitch_live = check_twitch_gql(handles)
            except Exception as exc:
                print(f"[warn] Twitch GQL failed, falling back to HTML: {exc}", file=sys.stderr)
                for h in handles:
                    res = check_twitch_html_fallback(h)
                    if res:
                        twitch_live[h.lower()] = res

    youtube_live = {}
    for s in youtube_entries:
        h = s.get("handle")
        if not h:
            continue
        res = check_youtube_live(h)
        if res:
            youtube_live[h.lower()] = res

    live_list = []
    for s in enabled:
        platform = (s.get("platform") or "").lower()
        handle = (s.get("handle") or "").strip()
        if not handle:
            continue
        info = None
        if platform == "twitch":
            info = twitch_live.get(handle.lower())
        elif platform == "youtube":
            info = youtube_live.get(handle.lower())
        if info:
            live_list.append(
                {
                    "name": s.get("name") or handle,
                    "platform": platform,
                    "handle": handle,
                    "url": s.get("url") or (
                        f"https://www.twitch.tv/{handle}"
                        if platform == "twitch"
                        else f"https://www.youtube.com/@{handle.lstrip('@')}"
                    ),
                    "title": info.get("title") or "",
                    "game": info.get("game") or "",
                    "viewers": info.get("viewers"),
                    "video_id": info.get("video_id"),
                    "thumbnail": (
                        f"https://static-cdn.jtvnw.net/previews-ttv/live_user_{handle.lower()}-1280x720.jpg"
                        if platform == "twitch"
                        else (f"https://i.ytimg.com/vi/{info.get('video_id')}/hqdefault.jpg" if info.get("video_id") else None)
                    ),
                }
            )
    return live_list


def main():
    parser = argparse.ArgumentParser(description="Scan Icelandic streamers for live status.")
    parser.add_argument("--force", action="store_true", help="Write live.json even if live list is unchanged.")
    args = parser.parse_args()

    if not STREAMERS_PATH.exists():
        print(f"Missing {STREAMERS_PATH}", file=sys.stderr)
        return 1

    streamers = json.loads(STREAMERS_PATH.read_text(encoding="utf-8"))
    live_list = scan_streamers(streamers)

    existing_live = None
    if LIVE_PATH.exists():
        try:
            existing_data = json.loads(LIVE_PATH.read_text(encoding="utf-8"))
            existing_live = existing_data.get("live")
        except Exception:
            existing_live = None

    if not args.force and existing_live == live_list:
        print(f"No live changes ({len(live_list)} live). Leaving live.json untouched.")
        return 0

    now_iso = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    output = {
        "updated_at": now_iso,
        "live": live_list,
    }
    LIVE_PATH.write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Updated live.json ({len(live_list)} live) at {now_iso}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
