#!/usr/bin/env bash
# Scrapes upcoming concerts from ceskafilharmonie.cz/program. Same output
# schema as the other ensemble scrapers — see ../SKILL.md step 5 for the
# normalised JSON shape.
#
# ČF uses Umbraco; each event card is an element of the class `event` with a
# `<time datetime="ISO">` for the date and the title inside the
# `event__headline` anchor. The classes beside `event` change (`event
# style-default` became `event event--program style-default` in 2026-12, which
# emptied every page fetched since), so only `event` itself is matched.

set -u

# Shared Prague-time helper (see lib/prague_time.py).
lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
export PYTHONPATH="$lib_dir${PYTHONPATH:+:$PYTHONPATH}"

# Every page goes through the shared cache (skills/lib/kp_fetch.py): a
# listing is re-checked about monthly, under a per-host budget and cooldown.
KP_FETCH="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)/lib/kp_fetch.py"

URL="https://www.ceskafilharmonie.cz/program"
ENSEMBLE_NAME="Česká filharmonie"

# The listing is paginated (`/program/?stranka=N`, ~20 cards per page) and the
# season runs Sep–Jun, so page 1 alone is only the next few weeks — that is how
# the 2026-08-16 season run ended up with 3 ČF concerts instead of 20. Walk the
# pages until one yields no event cards, then parse the concatenation.
MAX_PAGES=20
TMP=$(mktemp -t cf-XXXXXX.html)
PAGE_TMP=$(mktemp -t cf-page-XXXXXX.html)
trap 'rm -f "$TMP" "$PAGE_TMP"' EXIT

# The one pattern of a card, for the loop and for the parser below.
export CARD='<[^>]+class="event(?:\s[^"]*)?"'
page=1
while [ "$page" -le "$MAX_PAGES" ]; do
    if [ "$page" -eq 1 ]; then
        PAGE_URL="$URL"
    else
        PAGE_URL="$URL/?stranka=$page"
    fi
    python3 "$KP_FETCH" get --kind listing --page-of "$URL" "$PAGE_URL" >"$PAGE_TMP" || break
    [ ! -s "$PAGE_TMP" ] && break
    CARDS=$(python3 -c '
import os, re, sys
print(len(re.findall(os.environ["CARD"], open(sys.argv[1], encoding="utf-8").read())))
' "$PAGE_TMP" 2>/dev/null || echo 0)
    [ "${CARDS:-0}" -eq 0 ] && break
    cat "$PAGE_TMP" >> "$TMP"
    page=$((page + 1))
done

# The title counts the pages ("Stránka 3 z 6"). Fewer read than that is a
# truncated season, not a short one: say so instead of passing it on quietly.
LAST=$(cat "$TMP" "$PAGE_TMP" | grep -oE 'Stránka [0-9]+ z [0-9]+' | awk '{ if ($4 > n) n = $4 } END { print n + 0 }')
[ $((page - 1)) -lt "${LAST:-0}" ] && echo "INCOMPLETE=$URL read $((page - 1)) of $LAST pages" >&2

[ ! -s "$TMP" ] && { echo '[]'; exit 0; }

HTML_PATH="$TMP" ENSEMBLE="$ENSEMBLE_NAME" python3 - <<'PY'
import os, re, html, json
from prague_time import stamp
src = open(os.environ["HTML_PATH"], encoding="utf-8").read()
ensemble = os.environ["ENSEMBLE"]

cards = re.split(os.environ["CARD"], src)
items = []
seen = set()

for c in cards[1:]:
    h_m = re.search(
        r'class="event__headline">.*?<a[^>]+href="([^"]+)"[^>]*>(.+?)</a>',
        c, re.DOTALL,
    )
    t_m = re.search(r'<time[^>]+datetime="([^"]+)"', c)
    if not (h_m and t_m):
        continue

    # The href carries entities too ("…/38700-&#x10D;esk&#xE1;-filharmonie/"),
    # and an unescaped one becomes both a dead link and an unstable dedup key.
    href, raw_title = html.unescape(h_m.group(1)), h_m.group(2)

    title = html.unescape(re.sub(r'<[^>]+>', '', raw_title))
    title = re.sub(r'\s+', ' ', title).strip()

    # Bare Prague wall time until 2026-09, an entity-escaped offset since.
    dt = stamp(t_m.group(1))
    if dt is None:
        continue

    # ČF renders ONE CARD PER EVENING, every night of a run pointing at the
    # same event URL. Deduplicating on the URL alone therefore kept the first
    # night and silently dropped the rest — Yuja Wang plays 9., 10. and 11.
    # December and the pool held only the 9th. The evening is the identity.
    if (href, dt) in seen:
        continue
    seen.add((href, dt))

    items.append({
        "ensemble": ensemble,
        "venue": None,                       # populated below from event__body if available
        "title": title,
        "starts_at": dt,
        "artists": [ensemble],
        "url": "https://www.ceskafilharmonie.cz" + href,
        "price_czk": None,
    })

# The listing knows the title and the evening; the programme lives on the
# detail page. Reading it here — once per production URL, not once per
# evening — is what keeps a card from reaching the planner empty. Set
# KP_SKIP_DETAILS=1 to emit the listing alone (faster, for parser work on
# the listing itself).
if not os.environ.get("KP_SKIP_DETAILS"):
    import detail
    detail.enrich(items, "cf")

print(json.dumps(items, ensure_ascii=False))
PY
