# ⚖️ Lög & Sanngirni — PINCH skrá

**Staðfest:** 2026-12-21 (Atlantic/Reykjavik)
**Eigandi:** Master, Tölvuleikjasamfélagið Hub
**Opinber texti:** [skilmalar.html](skilmalar.html), "Síðast uppfært: 21. desember 2026"

This file is a permanent, git-timestamped record of the legal, IP, privacy and consumer-law safeguards built into the hub.

## Fyrstu varnirnar (fyrir 21. des 2026)
1. ✅ **Generic tributes, no trademarks:** themes and My Crib collectibles are original tributes (e.g. `32-Bit BIOS`, `16-Bit Console`, `Bliss 2001`). No Sega/Sony/Nintendo/Xbox/Microsoft names or logos.
2. ✅ **Í Beinni is link-only:** a thumbnail that links out to the streamer's own Twitch/YouTube channel. No embedded live video. A streamer who asks to be removed is taken off the list right away.
3. ✅ **skilmalar.html:** Icelandic/EEA GDPR (lög nr. 90/2018), 13+ age limit, no tracking cookies, illegal-content reporting (DSA), and ELO/duels for fun only with no gambling.

## Nýjar varnir (2026-12-21)
4. ✅ **Fréttir & heimildir:** news cards show only a headline, a short original summary and a link back to the source (e.g. Vísir/Leikjavísir). No full articles are copied and no press photos are re-hosted. *Audit 2026-12-21: news.json has 10 items, each short (max ~540 chars including the link).*
5. ✅ **Vörumerki, þemu & páskaegg:** retro easter eggs, including the arrow/controller sequence, are unbranded. The sequence is never called the "Konami Code" publicly and uses no Konami branding. *Audit 2026-12-21: 0 matches for "Konami" in index.html and news.json.*
6. ✅ **GDPR eyðing:** members can delete their own account from their profile with `🗑️ Eyða aðganginum mínum`, or by emailing tolvuleikjasamfelagid@gmail.com. Email requests are completed within 30 days.
7. ✅ **Samstarf & kynningar (Neytendastofa):** any paid sponsorship, ad or gifted-key promo is always labeled `Samstarf` or `Kynning` and is never disguised as news.
8. ✅ **Málfrelsi & takedowns:** open discussion and honest criticism (including in `Ábendingar`) are welcome. Doxxing, real threats, piracy links and other people's private info are removed once reported.

## Tæknileg útfærsla
- Supabase migration `gdpr_delete_my_account` adds `public.delete_my_account()`. It is `SECURITY DEFINER` with `search_path = ''`, and only `authenticated` users can execute it (it is revoked from PUBLIC and anon).
  - It refuses callers who are not signed in, and it refuses Master (`is_admin`) with "Master aðgangi verður að eyða handvirkt."
  - It deletes the caller's forum_votes, forum_replies, forum_threads, crib_state, admin_roles, duels and profiles rows and their auth user. It sets references in duels.winner_id, admin_roles.granted_by and site_settings.updated_by to null so no foreign keys break.
- Master-only card `⚖️ Lög & Sanngirni (PINCH skrá)` in Stjórnborð. Moderators cannot see it.

## Reglur fyrir framtíðina
- **2002 attic PC (desk-slot1) & the Bliss 2001 theme:** use original 2D art of a beige PC and CRT with a generic green-hill/blue-sky screen. No Windows/RM/Belkin marks, and never the real Bliss photo.
- New features follow the same rules: original art only, link to sources instead of copying them, collect as little data as possible, label all promos, and keep deletion working.
