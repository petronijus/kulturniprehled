"""The `events:ingest` PAT scope: the ticket-parser skill's narrow door.

A headless Claude session on the claudebox ingests a bought ticket with a
token scoped to `events:read events:ingest`. These tests walk the whole
ingest flow with such a token, prove it cannot reach anything outside that
flow (deletes, ticket downloads, cost edits, the season planner), that tokens
holding other scopes still cannot reach the ingest endpoints, and that
unrestricted credentials keep working exactly as before.
"""

from __future__ import annotations

from datetime import UTC, date, datetime, timedelta
from typing import Any

import httpx
import pytest
from fastapi import HTTPException
from httpx import AsyncClient
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from kp_api.adapters.auth import mint_pat
from kp_api.api.deps import AuthContext, require_scope
from kp_api.config import Settings
from kp_api.domain.models import User
from kp_api.domain.scopes import (
    ALL_SCOPES,
    SCOPE_DIGEST_READ,
    SCOPE_EVENTS_INGEST,
    SCOPE_EVENTS_READ,
    SCOPE_FEEDBACK_SIGN,
    SCOPE_SEASON_READ,
    SCOPE_SEASON_WRITE,
)
from tests.conftest import auth_header, login_as

_PDF = b"%PDF-1.4 fake-ticket"


def _starts_at() -> str:
    return (datetime.now(UTC) + timedelta(days=21)).isoformat().replace("+00:00", "Z")


def _event_payload() -> dict[str, Any]:
    return {
        "title": "Sukovo trio",
        "category": "concert",
        "starts_at": _starts_at(),
        "venue_timezone": "Europe/Prague",
        "source": "skill",
        "notes": "Program zatím nezveřejněn",
        "venue_address": "Rudolfinum, Alšovo nábřeží 12, 110 00 Praha 1",
    }


async def _owner(client: AsyncClient, db_session: AsyncSession) -> User:
    await login_as(client, "petr@example.com")
    user = await db_session.scalar(select(User).where(User.email == "petr@example.com"))
    assert user is not None
    return user


async def _pat(
    db_session: AsyncSession, settings: Settings, user: User, scopes: list[str] | None
) -> dict[str, str]:
    token = await mint_pat(db_session, user, name="test", settings=settings, scopes=scopes)
    await db_session.commit()
    return auth_header(token)


async def _put_blob(upload_url: str, content: bytes) -> None:
    async with httpx.AsyncClient(timeout=10.0) as raw:
        response = await raw.put(upload_url, content=content)
    assert response.status_code in (200, 204), response.text


async def _ingest(client: AsyncClient, headers: dict[str, str]) -> dict[str, str]:
    """Run every API call of skills/ticket-parser/SKILL.md, in its order,
    asserting each succeeds. Returns the ids created along the way."""

    # Dedup look-up before creating anything.
    listing = await client.get("/v1/events", headers=headers)
    assert listing.status_code == 200, listing.text

    # Step 6: create the event.
    created = await client.post("/v1/events", json=_event_payload(), headers=headers)
    assert created.status_code == 201, created.text
    event = created.json()
    event_id = event["id"]

    # Step 6.5: presigned cover upload, then PATCH the URL onto the event.
    image = await client.post(
        f"/v1/events/{event_id}/images/upload-url",
        json={"kind": "cover", "extension": "jpg"},
        headers=headers,
    )
    assert image.status_code == 200, image.text
    patched = await client.patch(
        f"/v1/events/{event_id}",
        json={"version": event["version"], "cover_image_url": image.json()["public_url"]},
        headers=headers,
    )
    assert patched.status_code == 200, patched.text
    assert patched.json()["cover_image_url"] == image.json()["public_url"]

    # Step 7: presigned ticket upload, PUT the PDF, register it.
    upload = await client.post(
        "/v1/tickets/upload-url",
        json={
            "event_id": event_id,
            "mime_type": "application/pdf",
            "original_filename": "ticket.pdf",
            "size_bytes": len(_PDF),
        },
        headers=headers,
    )
    assert upload.status_code == 201, upload.text
    await _put_blob(upload.json()["upload_url"], _PDF)
    registered = await client.post(
        "/v1/tickets",
        json={
            "event_id": event_id,
            "object_key": upload.json()["object_key"],
            "mime_type": "application/pdf",
            "original_filename": "ticket.pdf",
            "size_bytes": len(_PDF),
            "hash_sha256": "a" * 64,
        },
        headers=headers,
    )
    assert registered.status_code == 201, registered.text

    # Step 7.5: read the decoded codes back.
    tickets = await client.get(f"/v1/events/{event_id}/tickets", headers=headers)
    assert tickets.status_code == 200, tickets.text
    assert [t["id"] for t in tickets.json()["items"]] == [registered.json()["id"]]

    # Step 8: the ticket price as a cost.
    cost = await client.post(
        f"/v1/events/{event_id}/costs",
        json={"amount_cents": 169000, "kind": "ticket", "split": "shared", "paid_at": "2026-12-04"},
        headers=headers,
    )
    assert cost.status_code == 201, cost.text

    # Step 8.5: read the event for its playlist, PATCH the playlist URL.
    current = await client.get(f"/v1/events/{event_id}", headers=headers)
    assert current.status_code == 200, current.text
    playlist = await client.patch(
        f"/v1/events/{event_id}",
        json={
            "version": current.json()["version"],
            "spotify_playlist_url": "https://open.spotify.com/playlist/abc",
        },
        headers=headers,
    )
    assert playlist.status_code == 200, playlist.text

    # Step 11: a manual notification about the event.
    notified = await client.post(
        f"/v1/events/{event_id}/notifications",
        json={"message": "Lístky jsou v appce."},
        headers=headers,
    )
    assert notified.status_code == 201, notified.text

    return {
        "event_id": event_id,
        "ticket_id": registered.json()["id"],
        "cost_id": cost.json()["id"],
        "cost_version": str(cost.json()["version"]),
    }


@pytest.mark.asyncio
async def test_events_ingest_scope_runs_the_whole_ingest_flow(
    client: AsyncClient, settings: Settings, db_session: AsyncSession
) -> None:
    user = await _owner(client, db_session)
    headers = await _pat(db_session, settings, user, [SCOPE_EVENTS_INGEST])

    await _ingest(client, headers)


@pytest.mark.asyncio
async def test_claudebox_ingest_token_runs_the_whole_ingest_flow(
    client: AsyncClient, settings: Settings, db_session: AsyncSession
) -> None:
    # The scope set infra/claudebox/README.md tells you to mint.
    user = await _owner(client, db_session)
    headers = await _pat(db_session, settings, user, [SCOPE_EVENTS_READ, SCOPE_EVENTS_INGEST])

    await _ingest(client, headers)


@pytest.mark.asyncio
async def test_events_ingest_scope_rejected_outside_the_ingest_flow(
    client: AsyncClient, settings: Settings, db_session: AsyncSession
) -> None:
    user = await _owner(client, db_session)
    full = await _pat(db_session, settings, user, None)
    ids = await _ingest(client, full)
    ingest = await _pat(db_session, settings, user, [SCOPE_EVENTS_READ, SCOPE_EVENTS_INGEST])
    event_id, ticket_id, cost_id = ids["event_id"], ids["ticket_id"], ids["cost_id"]

    denied = [
        await client.delete(f"/v1/events/{event_id}", headers=ingest),
        await client.delete(f"/v1/tickets/{ticket_id}", headers=ingest),
        await client.get(f"/v1/tickets/{ticket_id}/url", headers=ingest),
        await client.get(f"/v1/events/{event_id}/costs", headers=ingest),
        await client.patch(
            f"/v1/costs/{cost_id}",
            json={"version": int(ids["cost_version"]), "amount_cents": 1},
            headers=ingest,
        ),
        await client.delete(f"/v1/costs/{cost_id}", headers=ingest),
        await client.post(
            "/v1/season/plans",
            json={"label": "2026/27", "starts_on": "2026-09-01", "ends_on": "2027-06-30"},
            headers=ingest,
        ),
        await client.get("/v1/season/plans/current", headers=ingest),
        await client.get("/v1/digest/context", headers=ingest),
        await client.get("/v1/sync", headers=ingest),
    ]
    assert [r.status_code for r in denied] == [403] * len(denied), [
        (r.request.method, r.request.url.path, r.status_code) for r in denied
    ]

    # Nothing it was refused actually happened.
    still_there = await client.get(f"/v1/events/{event_id}", headers=full)
    assert still_there.status_code == 200
    costs = await client.get(f"/v1/events/{event_id}/costs", headers=full)
    assert costs.json()["total_amount_cents"] == 169000


def _ingest_requests(event_id: str) -> list[tuple[str, str, dict[str, Any] | None]]:
    """Every ingest endpoint with a body that would pass validation, so a 403
    can only come from authorization."""

    return [
        ("GET", "/v1/events", None),
        ("POST", "/v1/events", _event_payload()),
        ("GET", f"/v1/events/{event_id}", None),
        ("PATCH", f"/v1/events/{event_id}", {"version": 1, "title": "Changed"}),
        (
            "POST",
            f"/v1/events/{event_id}/images/upload-url",
            {"kind": "cover", "extension": "jpg"},
        ),
        (
            "POST",
            "/v1/tickets/upload-url",
            {
                "event_id": event_id,
                "mime_type": "application/pdf",
                "original_filename": "ticket.pdf",
                "size_bytes": 16,
            },
        ),
        (
            "POST",
            "/v1/tickets",
            {
                "event_id": event_id,
                "object_key": f"tickets/{event_id}/missing.pdf",
                "mime_type": "application/pdf",
                "original_filename": "ticket.pdf",
                "size_bytes": 16,
                "hash_sha256": "a" * 64,
            },
        ),
        ("GET", f"/v1/events/{event_id}/tickets", None),
        (
            "POST",
            f"/v1/events/{event_id}/costs",
            {"amount_cents": 100, "paid_at": date(2026, 12, 4).isoformat()},
        ),
        ("POST", f"/v1/events/{event_id}/notifications", {"message": "x"}),
    ]


_OTHER_SCOPE_SETS = [
    pytest.param([SCOPE_SEASON_READ, SCOPE_SEASON_WRITE], id="season"),
    pytest.param([SCOPE_DIGEST_READ, SCOPE_FEEDBACK_SIGN], id="digest"),
]


@pytest.mark.asyncio
@pytest.mark.parametrize("scopes", _OTHER_SCOPE_SETS)
async def test_other_scopes_rejected_on_every_ingest_endpoint(
    client: AsyncClient, settings: Settings, db_session: AsyncSession, scopes: list[str]
) -> None:
    user = await _owner(client, db_session)
    full = await _pat(db_session, settings, user, None)
    created = await client.post("/v1/events", json=_event_payload(), headers=full)
    event_id = created.json()["id"]
    other = await _pat(db_session, settings, user, scopes)

    for method, path, body in _ingest_requests(event_id):
        response = await client.request(method, path, json=body, headers=other)
        assert response.status_code == 403, (method, path, response.text)


@pytest.mark.asyncio
async def test_events_read_scope_lists_but_cannot_ingest(
    client: AsyncClient, settings: Settings, db_session: AsyncSession
) -> None:
    # events:read alone keeps its old surface: the list, nothing else.
    user = await _owner(client, db_session)
    full = await _pat(db_session, settings, user, None)
    created = await client.post("/v1/events", json=_event_payload(), headers=full)
    event_id = created.json()["id"]
    reader = await _pat(db_session, settings, user, [SCOPE_EVENTS_READ])

    for method, path, body in _ingest_requests(event_id):
        response = await client.request(method, path, json=body, headers=reader)
        expected = 200 if (method, path) == ("GET", "/v1/events") else 403
        assert response.status_code == expected, (method, path, response.text)


@pytest.mark.asyncio
async def test_unrestricted_pat_still_runs_the_ingest_flow(
    client: AsyncClient, settings: Settings, db_session: AsyncSession
) -> None:
    user = await _owner(client, db_session)
    full = await _pat(db_session, settings, user, None)

    ids = await _ingest(client, full)

    # …and keeps the endpoints the ingest scope is refused.
    assert (await client.get(f"/v1/tickets/{ids['ticket_id']}/url", headers=full)).status_code == (
        200
    )
    assert (await client.delete(f"/v1/events/{ids['event_id']}", headers=full)).status_code == 204


@pytest.mark.asyncio
async def test_access_jwt_still_runs_the_ingest_flow(client: AsyncClient) -> None:
    pair = await login_as(client, "petr@example.com")

    await _ingest(client, auth_header(pair["access_token"]))


def _context(scopes: frozenset[str] | None) -> AuthContext:
    return AuthContext(user=User(email="petr@example.com", name="Petr"), scopes=scopes)


@pytest.mark.asyncio
async def test_require_scope_admits_any_listed_scope() -> None:
    dep = require_scope(SCOPE_EVENTS_READ, SCOPE_EVENTS_INGEST)

    for scopes in (
        None,
        frozenset({SCOPE_EVENTS_READ}),
        frozenset({SCOPE_EVENTS_INGEST}),
        frozenset({SCOPE_EVENTS_INGEST, SCOPE_SEASON_READ}),
    ):
        assert (await dep(_context(scopes))).email == "petr@example.com"

    with pytest.raises(HTTPException) as denied:
        await dep(_context(frozenset({SCOPE_SEASON_READ})))
    assert denied.value.status_code == 403
    assert denied.value.detail == "missing required scope: events:read or events:ingest"

    with pytest.raises(HTTPException):
        await dep(_context(frozenset()))


def test_require_scope_refuses_unknown_or_missing_scopes() -> None:
    assert SCOPE_EVENTS_INGEST in ALL_SCOPES
    with pytest.raises(ValueError, match="unknown scope"):
        require_scope("events:ingset")
    with pytest.raises(ValueError, match="at least one"):
        require_scope()
