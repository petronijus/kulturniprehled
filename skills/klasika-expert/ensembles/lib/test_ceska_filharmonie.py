#!/usr/bin/env python3
"""The ČF scraper over a filled cache: no network, both markups of a card, a truncated listing."""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import subprocess
import tempfile
import time

SCRAPER = pathlib.Path(__file__).resolve().parent.parent / "ceska-filharmonie.sh"
URL = "https://www.ceskafilharmonie.cz/program"
OLD, NEW = "event style-default", "event event--program style-default content-aligned-to-top "


def card(css: str, number: int, day: str) -> str:
    return (
        f'<div class="event-wrap"><div class="{css}"><div class="event__dates">'
        f'<time datetime="{day}T19:30:00.0000000&#x2B;01:00"></time></div>'
        f'<h3 class="event__headline"><a href="/event/{number}-x/">Concert {number}</a></h3>'
        "</div></div>"
    )


def scrape(pages: dict[int, str]) -> tuple[list[dict], str]:
    with tempfile.TemporaryDirectory() as cache:
        folder = pathlib.Path(cache) / "pages"
        folder.mkdir()
        now = time.time()
        # Every page past the last is known to be missing, so nothing is asked of the site.
        for number in range(1, 22):
            url = URL if number == 1 else f"{URL}/?stranka={number}"
            key = hashlib.sha256(url.encode()).hexdigest()
            status = 200 if number in pages else 404
            meta = {
                "url": url,
                "kind": "listing",
                "status": status,
                "fetched_at": now,
                "checked_at": now,
            }
            (folder / f"{key}.json").write_text(json.dumps(meta))
            (folder / f"{key}.body").write_text(pages.get(number, ""), encoding="utf-8")
        env = {
            **os.environ,
            "KP_FETCH_CACHE": cache,
            "KP_SKIP_DETAILS": "1",
            "KP_FETCH_REFRESH": "",
        }
        done = subprocess.run(
            ["bash", str(SCRAPER)], env=env, capture_output=True, text=True, check=True, timeout=60
        )
        assert "KP_FETCH fetched" not in done.stderr, done.stderr
        return json.loads(done.stdout), done.stderr


def title(number: int, of: int) -> str:
    return f"<title>Program | Stránka {number} z {of} |</title>"


def main() -> None:
    items, said = scrape(
        {
            1: card(OLD, 1, "2027-01-06") + card(OLD, 1, "2027-01-07"),
            2: title(2, 3) + card(NEW, 2, "2027-02-09"),
            3: title(3, 3) + card(NEW, 3, "2027-03-06"),
        }
    )
    assert [item["starts_at"][:10] for item in items] == [
        "2027-01-06",
        "2027-01-07",
        "2027-02-09",
        "2027-03-06",
    ], items
    assert "INCOMPLETE" not in said, said
    print("ok   - a card is known by its class `event`, whatever stands beside it")

    items, said = scrape(
        {1: card(NEW, 1, "2027-01-06"), 2: title(2, 6) + '<div class="tile">new</div>'}
    )
    assert len(items) == 1 and f"INCOMPLETE={URL} read 1 of 6 pages" in said, said
    print("ok   - a listing that ends before its last page is reported")


if __name__ == "__main__":
    main()
