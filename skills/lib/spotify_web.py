"""Spotify Web API access for the skills' Python scripts (program-links' resolve.py and tracks.py).

The same two routes as `spotify-api`, the shell helper the SKILL.md steps use (ai-config
`scripts/spotify-api`):

* **credproxy** — on an agent host set up with credproxy's add-agent (the claudebox, which has no
  1Password on purpose): requests go through the proxy, which holds the 1Password item
  `Spotify API key`, runs the refresh-token grant itself and attaches the access token. This process
  never holds a credential. CREDPROXY=0 forces the direct route.
* **direct** — the desktop and the MacBook: `SP_TOKEN` if the caller already has an access token,
  otherwise one refresh-token exchange per process from that 1Password item (vault Agents), read
  with `op` straight into memory and never printed.

    from spotify_web import Spotify
    sp = Spotify.from_env()
    with sp.open("https://api.spotify.com/v1/search?q=…&type=album") as resp: ...
"""

from __future__ import annotations

import base64
import json
import os
import ssl
import subprocess
import urllib.parse
import urllib.request
from pathlib import Path

TOKEN_URL = "https://accounts.spotify.com/api/token"
OP_ITEM = "Spotify API key"


def credproxy_config() -> Path | None:
    """The credproxy client config directory when this host is set up for it, else None."""
    if os.environ.get("CREDPROXY") == "0":
        return None
    conf = Path(os.environ.get("CREDPROXY_CONFIG") or Path.home() / ".config/credproxy")
    names = ("agent-name", "agent-password", "address", "ca-bundle.pem")
    return conf if all((conf / n).is_file() for n in names) else None


def _op_field(field: str) -> str:
    out = subprocess.run(
        [
            "op",
            "item",
            "get",
            OP_ITEM,
            "--account",
            os.environ.get("OP_ACCOUNT", "my"),
            "--fields",
            f"label={field}",
            "--reveal",
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    ).stdout.strip()
    if not out:
        raise RuntimeError(
            f"cannot read '{OP_ITEM}' field '{field}' from 1Password (op signed in?)"
        )
    return out


def exchange_refresh_token() -> str:
    """One refresh-token grant with the 1Password item; returns the access token (never printed)."""
    client_id, client_secret, refresh = (
        _op_field(f) for f in ("client ID", "client secret", "refresh_token")
    )
    pair = f"{urllib.parse.quote_plus(client_id)}:{urllib.parse.quote_plus(client_secret)}".encode()
    req = urllib.request.Request(
        TOKEN_URL,
        data=urllib.parse.urlencode(
            {"grant_type": "refresh_token", "refresh_token": refresh}
        ).encode(),
        headers={
            "Authorization": "Basic " + base64.b64encode(pair).decode(),
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            token = json.loads(resp.read()).get("access_token")
    except Exception as exc:  # never the body: an error reply may echo the client
        raise RuntimeError(f"Spotify token exchange failed: {type(exc).__name__}") from None
    if not isinstance(token, str) or not token:
        raise RuntimeError("Spotify token exchange returned no access_token")
    return token


class Spotify:
    def __init__(
        self, opener: urllib.request.OpenerDirector, headers: dict[str, str], via: str
    ) -> None:
        self._opener, self._headers, self.via = opener, headers, via

    @classmethod
    def from_env(cls) -> Spotify:
        conf = credproxy_config()
        if conf is not None:
            read = lambda name: (conf / name).read_text().strip()  # noqa: E731
            proxy = f"http://{read('agent-name')}:{read('agent-password')}@{read('address')}"
            # The proxy re-signs TLS with its own CA; the bundle holds it next to the public roots.
            context = ssl.create_default_context(cafile=str(conf / "ca-bundle.pem"))
            opener = urllib.request.build_opener(
                urllib.request.ProxyHandler({"https": proxy, "http": proxy}),
                urllib.request.HTTPSHandler(context=context),
            )
            return cls(opener, {}, "credproxy")
        token = os.environ.get("SP_TOKEN") or exchange_refresh_token()
        return cls(urllib.request.build_opener(), {"Authorization": "Bearer " + token}, "direct")

    def request(self, url: str) -> urllib.request.Request:
        return urllib.request.Request(url, headers=dict(self._headers))

    def open(self, url_or_request: str | urllib.request.Request, timeout: float = 30):
        req = self.request(url_or_request) if isinstance(url_or_request, str) else url_or_request
        return self._opener.open(req, timeout=timeout)
