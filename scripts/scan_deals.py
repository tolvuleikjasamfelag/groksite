#!/usr/bin/env python3
"""Lean daily Markaður scanner for Tölvuleikjasamfélagið Hub.

Stdlib only. Fetches public category pages / public product JSON from Icelandic stores,
keeps ONLY videogame consoles (Leikjatölva), graphics cards (Skjákort) and CPUs (Örgjörvi),
matches identical models across stores, and writes deals.json with the lowest verified
in-stock price plus the next-best store for comparison.

Honesty rules: every price, store and URL comes from a live fetch in this run.
Each store fails independently. If fewer than 3 deals are found, deals.json is left untouched.
"""
import datetime
import html
import json
import os
import re
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "deals.json")
UA = "TolvuleikjasamfelagidHub/1.0 (daily Markadur price check; +https://github.com/tolvuleikjasamfelag/groksite)"
TIMEOUT = 15
CATS = ["Leikjatölva", "Skjákort", "Örgjörvi"]
MAX_DEALS = 15
PER_CAT_TARGET = 4

MONTHS = ["janúar", "febrúar", "mars", "apríl", "maí", "júní", "júlí",
          "ágúst", "september", "október", "nóvember", "desember"]


def fetch(url, binary=False):
    req = urllib.request.Request(url, headers={
        "User-Agent": UA,
        "Accept": "text/html,application/json;q=0.9,*/*;q=0.8",
        "Accept-Language": "is,en;q=0.5",
    })
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        data = r.read()
    return data if binary else data.decode("utf-8", "replace")


def isk(n):
    return f"{int(round(n)):,}".replace(",", ".") + " kr"


def parse_isk(s):
    if s is None:
        return None
    s = html.unescape(str(s))
    m = re.search(r"(\d[\d.\s]*)", s)
    if not m:
        return None
    digits = re.sub(r"[^\d]", "", m.group(1))
    return int(digits) if digits else None


def clean(s):
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", s or ""))).strip()


# ---------------------------------------------------------------- stores

def scan_kisildalur():
    """Kísildalur (kd.is) public JSON API used by its own storefront."""
    out = []
    for cat_id, cat in ((9, "Örgjörvi"), (12, "Skjákort")):
        d = json.loads(fetch(f"https://kd.is/api/categories/{cat_id}?includes=public_products"))
        for p in d.get("public_products") or []:
            if p.get("is_deleted") or not p.get("visible", 1):
                continue
            price = p.get("price") or p.get("base_price")
            if not isinstance(price, (int, float)) or price <= 0:
                continue
            stock = p.get("in_stock")
            in_stock = isinstance(stock, (int, float)) and stock > 0
            cls = ((p.get("properties") or {}).get("class") or {})
            cls = cls.get("value", "") if isinstance(cls, dict) else str(cls)
            out.append({
                "store": "Kísildalur", "category": cat, "name": clean(p.get("name")),
                "price": int(round(price)), "in_stock": in_stock, "hint": cls,
                "url": f"https://kd.is/category/{cat_id}/products/{p.get('id')}",
            })
    return out


def _computer_page(path):
    s = fetch("https://www.computer.is" + path)
    items = []
    for b in s.split('class="product-item slideItem category-product"')[1:]:
        b = b[:8000]
        m = re.search(r'<h3 class="product-title">\s*<a href="([^"]+)">(.*?)</a>', b, re.S)
        pr = re.search(r'<span class="product-price[^"]*">\s*<a[^>]*>(.*?)</a>', b, re.S)
        st = re.search(r'<span class="status-text">(.*?)</span>', b, re.S)
        if not m or not pr:
            continue
        items.append((clean(m.group(2)), m.group(1), parse_isk(pr.group(1)), clean(st.group(1)) if st else ""))
    pages = [int(x) for x in re.findall(r'\?page=(\d+)"', s)]
    return items, (max(pages) if pages else 1)


def scan_computer():
    out = []
    for slug, cat in (("orgjorvar", "Örgjörvi"), ("skjakort", "Skjákort")):
        items, pages = _computer_page(f"/is/products/{slug}")
        for pg in range(2, min(pages, 6) + 1):
            time.sleep(0.5)
            more, _ = _computer_page(f"/is/products/{slug}/?page={pg}")
            items += more
        for name, href, price, status in items:
            if not price:
                continue
            url = href if href.startswith("http") else "https://www.computer.is" + href
            out.append({"store": "Computer.is", "category": cat, "name": name, "price": price,
                        "in_stock": status.lower().startswith("til á lager"), "hint": "", "url": url})
    return out


def _next_data(s):
    m = re.search(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', s, re.S)
    return json.loads(m.group(1)) if m else None


def scan_tolvulistinn():
    out = []
    for path, cat in (("ihlutir/orgjorvar", "Örgjörvi"), ("ihlutir/skjakort", "Skjákort"),
                      ("tolvur/leikjatolvur/leikjatolvur", "Leikjatölva")):
        d = _next_data(fetch(f"https://tl.is/{path}.html"))
        rq = d["props"]["apolloState"]["data"]["ROOT_QUERY"]
        hits = []
        for k, v in rq.items():
            if k.startswith("rzfAlgoliaFilterProducts") and "attributesToRetrieve" in k and isinstance(v, dict):
                hits = v.get("hits") or []
        for h in hits:
            p = ((h.get("price") or {}).get("ISK") or {})
            price = p.get("default")
            if not isinstance(price, (int, float)) or price <= 0:
                continue
            slug = (h.get("url") or "").rstrip("/").split("/")[-1]
            if not slug.endswith(".html"):
                continue
            name = clean(h.get("name"))
            preorder = "forsala" in name.lower()
            in_stock = bool(h.get("in_stock")) and not preorder and not h.get("rz_b_product")
            out.append({"store": "Tölvulistinn", "category": cat, "name": name, "price": int(round(price)),
                        "in_stock": in_stock, "hint": "", "url": "https://tl.is/" + slug})
    return out


def _tek_cards(url):
    s = fetch(url)
    res = []
    for c in re.split(r"<form[^>]*oe_product_cart", s)[1:]:
        c = c[:15000]
        lab = re.match(r'[^>]*aria-label="([^"]+)"', c)
        href = re.search(r'href="(/shop/[^"]+)"', c)
        cur = re.search(r'tt-offer-current.*?<span class="oe_currency_value">([^<]+)</span>', c, re.S)
        vals = re.findall(r'<span class="oe_currency_value">([^<]+)</span>', c)
        badges = [clean(x).lower() for x in re.findall(r'o_wsale_stock_badge[^"]*"[^>]*>(.*?)</span>', c, re.S)]
        price = parse_isk(cur.group(1)) if cur else (parse_isk(vals[0]) if vals else None)
        if not lab or not href or not price:
            continue
        name = clean(lab.group(1))
        in_stock = any(b.startswith("til á lager") for b in badges) and "forsala" not in name.lower()
        res.append((name, "https://www.tolvutek.is" + html.unescape(href.group(1)), price, in_stock, badges))
    pages = [int(x) for x in re.findall(r"/page/(\d+)", s)]
    return res, (max(pages) if pages else 1)


def scan_tolvutek():
    out = []
    sources = [("https://www.tolvutek.is/shop/category/tolvur-og-skjair-ihlutir-orgjorvar-559", "Örgjörvi"),
               ("https://www.tolvutek.is/shop/category/tolvur-og-skjair-ihlutir-skjakort-554", "Skjákort"),
               ("https://www.tolvutek.is/shop/category/418", "Leikjatölva")]
    for base, cat in sources:
        items, pages = _tek_cards(base)
        seen = {i[1] for i in items}
        for pg in range(2, min(pages, 6) + 1):
            time.sleep(0.5)
            more, _ = _tek_cards(base + f"/page/{pg}")
            new = [i for i in more if i[1] not in seen]
            if not new:
                break
            seen.update(i[1] for i in new)
            items += new
        for name, url, price, in_stock, _ in items:
            out.append({"store": "Tölvutek", "category": cat, "name": name, "price": price,
                        "in_stock": in_stock, "hint": "", "url": url})
    return out


def scan_elko():
    """ELKO: consoles only (ELKO's component category is storage, no GPUs/CPUs)."""
    out = []
    for slug in ("play-station-leikjatolvur-208", "nintendo-switch-leikjatolvur-211",
                 "steam-deck-leikjatolvur-378", "asus-rog-ally-leikjatolvur-380",
                 "lenovo-legion-go-leikjatolvur-381"):
        pp = _next_data(fetch(f"https://elko.is/voruflokkar/{slug}"))["props"]["pageProps"]
        urls = {}
        for x in pp.get("listItems") or []:
            u = x.get("item")
            if isinstance(u, str):
                urls[u.rstrip("/").split("/")[-1].upper()] = u
        results = pp["serverState"]["initialResults"]["products"]["results"]
        for h in results[0].get("hits") or []:
            ws = (h.get("listings") or {}).get("webshop") or {}
            pr = ws.get("price") or {}
            price = pr.get("discountedPrice") or pr.get("price")
            if not isinstance(price, (int, float)) or price <= 0:
                continue
            url = urls.get(str(h.get("sku", "")).upper())
            if not url:
                continue
            name = clean(h.get("name"))
            banner = str(h.get("banner") or "").lower()
            preorder = "forsala" in banner or "forsala" in name.lower()
            out.append({"store": "ELKO", "category": "Leikjatölva", "name": name, "price": int(round(price)),
                        "in_stock": bool(h.get("isInStockWeb")) and not preorder, "hint": "", "url": url})
        time.sleep(0.4)
    return out


STORES = [("Kísildalur", scan_kisildalur), ("ELKO", scan_elko), ("Computer.is", scan_computer),
          ("Tölvulistinn", scan_tolvulistinn), ("Tölvutek", scan_tolvutek)]

# ---------------------------------------------------------------- classification

GPU_EXCLUDE = re.compile(r"haldar|stuðning|studning|riser|bracket|waterblock|vatnsblokk|vertical|kit\b|"
                         r"usb|adapter|breytistykki|kapall|kaplar|sync|option board|bakplata|backplate|"
                         r"kæli|kaeli|vifta|viftur|tölva |turn", re.I)
CPU_EXCLUDE = re.compile(r"kæl|koel|vifta|cooler|móðurborð|modurbord|pasta|krem|tölva |turn|samsett", re.I)
CONSOLE_EXCLUDE = re.compile(r"stýripinn|styripinn|hleðslu|hledslu|standur|taska|task|hulstur|kapall|"
                             r"heyrnartól|heyrnartol|gjafabréf|gjafabref|tengikví|tengikvi|grip|gleraugu|"
                             r"portal|arcade|spilakassi|vasa|retro|evercade|pocket|flashback|plug|"
                             r"handleikjat|game & watch|leikjaskápur|skjár|fjarstýring|leikur|leikir|"
                             r"\bleikur\b|diskadrif|minniskort|micro ?sd", re.I)
BUNDLE = re.compile(r"\+|\bmeð\b.*\b(mario|kart|super|pok[eé]mon|pokopia|zelda|animal|sports|gta)\b", re.I)
# Game bundles / special editions that ship with a game are not the plain console.
CONSOLE_GAME = re.compile(r"mario|\bkart\b|pok[eé]mon|pokopia|zelda|\btotk\b|animal crossing|sports resort|"
                          r"\bgta\b|hyrule|\bleikur fylgir|\bmeð leik", re.I)


# Models sold in only one memory size; used when a listing omits the GB figure.
FIXED_VRAM = {"rtx 5050": "8gb", "rtx 5060": "8gb", "rtx 5070": "12gb", "rtx 5070 ti": "16gb",
              "rtx 5080": "16gb", "rtx 5090": "32gb", "rtx 4070": "12gb", "rtx 4070 ti": "12gb",
              "rtx 4080": "16gb", "rtx 4090": "24gb", "rx 9070": "16gb", "rx 9070 xt": "16gb",
              "rx 9070 gre": "12gb"}
GPU_ALLOWED = re.compile(r"^(rtx [45]\d{3}( ti| super)?|rx [79]\d{3}( xt| gre| m)?|arc (pro )?[ab]\d{3})\b")


def gpu_key(name):
    n = name.lower().replace("-", " ")
    m = re.search(r"\brtx\s*(\d{4})\s*(ti|super)?\b", n)
    if m:
        base = f"rtx {m.group(1)}" + (f" {m.group(2)}" if m.group(2) else "")
    else:
        m = re.search(r"\brx\s*(\d{4})\s*(xt|gre|m)?\b", n)
        if m:
            base = f"rx {m.group(1)}" + (f" {m.group(2)}" if m.group(2) else "")
        else:
            m = re.search(r"\barc\s*(pro\s*)?([ab]\d{3})\b", n)
            if not m:
                return None
            base = "arc " + ("pro " if m.group(1) else "") + m.group(2)
    if not GPU_ALLOWED.match(base):
        return None  # only RTX 40/50, RX 7000/9000 and Intel Arc
    mem = re.search(r"\b(\d{1,2})\s*g(?:b)?\b", n)
    size = f"{mem.group(1)}gb" if mem else FIXED_VRAM.get(base, "")
    return base + (f" {size}" if size else "")


def cpu_key(name):
    n = name.lower()
    m = re.search(r"\bryzen\s*([3579])\s*(\d{4})\s*(x3d2|x3d|xt|x|gt|g|f)?\b", n)
    if m:
        return f"ryzen {m.group(1)} {m.group(2)}{m.group(3) or ''}"
    m = re.search(r"\bcore\s*ultra\s*([3579])\s*(\d{3})\s*(kf|k|f)?\b(\s*plus\b)?", n)
    if m:
        return f"core ultra {m.group(1)} {m.group(2)}{m.group(3) or ''}" + (" plus" if m.group(4) else "")
    m = re.search(r"\b(?:core\s*)?i([3579])[\s-]*(\d{4,5})\s*(kf|k|f|ks|t)?\b", n)
    if m:
        return f"core i{m.group(1)} {m.group(2)}{m.group(3) or ''}"
    return None


def console_key(name):
    n = name.lower()
    if re.search(r"playstation\s*5|\bps5\b", n):
        if "pro" in n:
            return "ps5 pro"
        slim = "slim" in n
        digital = bool(re.search(r"digital|stafræn|stafraen", n))
        if slim:
            return "ps5 slim digital" if digital else "ps5 slim disc"
        return "ps5 digital" if digital else "ps5 disc"
    if re.search(r"xbox\s*series\s*[xs]", n):
        return "xbox series x" if re.search(r"series\s*x", n) else "xbox series s"
    if "switch" in n and "nintendo" in n or re.search(r"\bswitch\s*2\b", n):
        if re.search(r"switch\s*2", n):
            return "switch 2"
        if "lite" in n:
            return "switch lite"
        if "oled" in n:
            return "switch oled"
        return "switch"
    if "steam deck" in n:
        oled = " oled" if "oled" in n else ""
        size = re.search(r"\b(64|256|512)\s*gb\b|\b(1|2)\s*tb\b", n)
        sz = ""
        if size:
            sz = f" {size.group(1)}gb" if size.group(1) else f" {size.group(2)}tb"
        return f"steam deck{oled}{sz}"
    if "rog" in n and "ally" in n:
        return "rog xbox ally x" if re.search(r"ally\s*x\b", n) else ("rog xbox ally" if "xbox" in n else "rog ally")
    if "legion go" in n:
        return "legion go s" if re.search(r"legion go s\b", n) else "legion go"
    return None


LABELS = {
    "ps5 pro": "PlayStation 5 Pro", "ps5 slim digital": "PlayStation 5 Slim Digital",
    "ps5 slim disc": "PlayStation 5 Slim (diskadrif)", "ps5 digital": "PlayStation 5 Digital",
    "ps5 disc": "PlayStation 5", "xbox series x": "Xbox Series X", "xbox series s": "Xbox Series S",
    "switch 2": "Nintendo Switch 2", "switch oled": "Nintendo Switch OLED", "switch lite": "Nintendo Switch Lite",
    "switch": "Nintendo Switch", "rog ally": "ASUS ROG Ally", "rog xbox ally": "ASUS ROG Xbox Ally",
    "rog xbox ally x": "ASUS ROG Xbox Ally X", "legion go": "Lenovo Legion Go", "legion go s": "Lenovo Legion Go S",
}


def label_for(cat, key):
    if cat == "Leikjatölva":
        if key in LABELS:
            return LABELS[key]
        if key.startswith("steam deck"):
            parts = key.split()[2:]
            return "Steam Deck " + " ".join(p.upper() for p in parts)
        return key
    if cat == "Skjákort":
        parts = key.split()
        mem = parts[-1].upper() if parts[-1].endswith("gb") else ""
        core = parts[:-1] if mem else parts
        core = " ".join(w.upper() if w not in ("pro",) else "Pro" for w in core)
        if core.startswith("RTX"):
            core = "GeForce " + core.replace(" TI", " Ti").replace(" SUPER", " Super")
        elif core.startswith("RX"):
            core = "Radeon " + core.replace(" XT", " XT").replace(" GRE", " GRE")
        elif core.startswith("ARC"):
            core = "Intel " + core.replace("ARC", "Arc")
        return (core + (" " + mem if mem else "")).strip()
    parts = key.split()
    if key.startswith("ryzen"):
        return f"AMD Ryzen {parts[1]} {parts[2].upper()}"
    if key.startswith("core ultra"):
        tail = " ".join(parts[3:]).replace("plus", "Plus").upper().replace("PLUS", "Plus")
        return f"Intel Core Ultra {parts[2]} {tail}".strip()
    if key.startswith("core i"):
        return f"Intel Core {parts[1]}-{parts[2].upper()}"
    return key


def classify(p):
    name = p["name"]
    cat = p["category"]
    if cat == "Skjákort":
        if GPU_EXCLUDE.search(name) or re.search(r"haldar|aukahlut|skjátengi", p.get("hint", ""), re.I):
            return None
        return gpu_key(name)
    if cat == "Örgjörvi":
        if CPU_EXCLUDE.search(name):
            return None
        return cpu_key(name)
    if cat == "Leikjatölva":
        if CONSOLE_EXCLUDE.search(name) or BUNDLE.search(name) or CONSOLE_GAME.search(name):
            return None
        if re.search(r"leikjaturn|(?<!leikja)tölva\b|fartölva", name, re.I):
            return None
        return console_key(name)
    return None


# ---------------------------------------------------------------- deals

def build_deals(products):
    groups = {}
    for p in products:
        if not p["in_stock"]:
            continue
        key = classify(p)
        if not key:
            continue
        p = dict(p, key=key)
        groups.setdefault((p["category"], key), []).append(p)

    candidates = []
    for (cat, key), items in groups.items():
        # cheapest listing per store
        per_store = {}
        for it in items:
            s = it["store"]
            if s not in per_store or it["price"] < per_store[s]["price"]:
                per_store[s] = it
        ranked = sorted(per_store.values(), key=lambda x: (x["price"], x["store"]))
        best = ranked[0]
        others = [r for r in ranked[1:]]
        comp = min(others, key=lambda x: x["price"]) if others else None
        candidates.append({"cat": cat, "key": key, "best": best, "comp": comp,
                           "savings": (comp["price"] - best["price"]) if comp else 0,
                           "stores": len(per_store), "listings": items})

    chosen = []
    quota = {"Leikjatölva": 4, "Skjákort": 5, "Örgjörvi": 5}

    def rank(c):
        # genuine savings first (biggest saving), then multi-store equal price, then single-store standouts
        if c["comp"] and c["savings"] > 0:
            return (0, -c["savings"], c["best"]["price"])
        if c["comp"]:
            return (1, 0, c["best"]["price"])
        return (2, 0, c["best"]["price"])

    for cat in CATS:
        pool = sorted([c for c in candidates if c["cat"] == cat], key=rank)
        chosen += pool[:quota[cat]]
    if len(chosen) < MAX_DEALS:
        rest = sorted([c for c in candidates if c not in chosen], key=rank)
        chosen += rest[:MAX_DEALS - len(chosen)]

    order = {c: i for i, c in enumerate(CATS)}
    chosen.sort(key=lambda c: (order[c["cat"]], -(c["savings"] if c["comp"] else -1), c["best"]["price"]))

    deals = []
    for c in chosen:
        b, comp = c["best"], c["comp"]
        name = label_for(c["cat"], c["key"])
        if c["cat"] == "Skjákort":
            # keep the board-partner model name of the cheapest listing (trimmed)
            nm = re.sub(r"^skjákort\s+", "", b["name"], flags=re.I)
            nm = re.sub(r"\s+skjákort\b", "", nm, flags=re.I).strip(" ,")
            name = nm or name
        d = {
            "name": name,
            "category": c["cat"],
            "model_key": c["key"],
            "price_isk": b["price"],
            "price_formatted": isk(b["price"]),
            "store": b["store"],
            "url": b["url"],
            "is_lowest": True,
            "compare_store": comp["store"] if comp else None,
            "compare_price_formatted": isk(comp["price"]) if comp else None,
            "savings_formatted": isk(c["savings"]) if comp and c["savings"] > 0 else None,
            "note": (f"Borið saman hjá {c['stores']} verslunum · Á lager" if comp else "Á lager"),
        }
        if comp:
            d["compare_url"] = comp["url"]
        deals.append(d)
    return deals, candidates


def verify_urls(deals):
    ok = []
    for d in deals:
        good = False
        try:
            req = urllib.request.Request(d["url"], headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
                body = r.read(3_000_000).decode("utf-8", "replace")
                good = r.status == 200 and "404" not in clean(re.search(r"<title>(.*?)</title>", body, re.S).group(1) if re.search(r"<title>(.*?)</title>", body, re.S) else "")
        except Exception as e:  # noqa
            print(f"  URL check failed {d['url']}: {e}", file=sys.stderr)
        if good:
            ok.append(d)
        else:
            print(f"  Dropping deal with unreachable URL: {d['name']} {d['url']}", file=sys.stderr)
        time.sleep(0.3)
    return ok


def main():
    products, scanned = [], []
    for store, fn in STORES:
        try:
            got = fn()
            if got:
                scanned.append(store)
            products += got
            print(f"{store}: {len(got)} products ({sum(1 for g in got if g['in_stock'])} in stock)")
        except Exception as e:  # noqa
            print(f"{store}: FAILED ({type(e).__name__}: {e})", file=sys.stderr)
        time.sleep(0.5)

    deals, candidates = build_deals(products)
    print(f"Matched models in stock: {len(candidates)}; selected {len(deals)} deals")
    if "--no-verify" not in sys.argv:
        deals = verify_urls(deals)

    for d in deals:
        print(f"  [{d['category']}] {d['name']} | {d['price_formatted']} @ {d['store']} | vs "
              f"{d['compare_price_formatted']} @ {d['compare_store']} | {d['url']}")

    if len(deals) < 3:
        print("Fewer than 3 verified deals; keeping existing deals.json unchanged.")
        return 0

    today = datetime.date.today()
    data = {
        "updated_at": today.isoformat(),
        "updated": f"{today.day}. {MONTHS[today.month - 1]} {today.year}",
        "stores_checked": scanned,
        "stores": scanned,
        "deals": deals,
        "categories": CATS,
    }
    new = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    old = ""
    if os.path.exists(OUT):
        with open(OUT, encoding="utf-8") as f:
            old = f.read()
    try:
        old_cmp = json.loads(old) if old else {}
    except Exception:  # noqa
        old_cmp = {}
    strip = lambda x: {k: v for k, v in x.items() if k not in ("updated_at", "updated")} if isinstance(x, dict) else x
    if strip(old_cmp) == strip(data):
        print("deals.json content unchanged (ignoring date).")
        return 0
    tmp = OUT + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(new)
    os.replace(tmp, OUT)
    print(f"Wrote {OUT} with {len(deals)} deals from {', '.join(scanned)}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
