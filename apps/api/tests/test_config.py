from kp_api.config import Settings


def test_google_oauth_audiences_single() -> None:
    s = Settings(google_oauth_client_id="web-id.apps.googleusercontent.com")
    assert s.google_oauth_audiences == ["web-id.apps.googleusercontent.com"]


def test_google_oauth_audiences_comma_separated() -> None:
    s = Settings(
        google_oauth_client_id="web-id.apps.googleusercontent.com,ios-id.apps.googleusercontent.com"
    )
    assert s.google_oauth_audiences == [
        "web-id.apps.googleusercontent.com",
        "ios-id.apps.googleusercontent.com",
    ]


def test_google_oauth_audiences_empty() -> None:
    s = Settings(google_oauth_client_id="")
    assert s.google_oauth_audiences == []


def test_google_oauth_audiences_strips_whitespace() -> None:
    s = Settings(google_oauth_client_id="  a  ,  b  ,, c  ")
    assert s.google_oauth_audiences == ["a", "b", "c"]


def test_minio_public_use_ssl_empty_env_means_unset(monkeypatch) -> None:
    # docker-compose passes the variable through as "" when .env omits it.
    monkeypatch.setenv("MINIO_PUBLIC_USE_SSL", "")
    assert Settings(_env_file=None).minio_public_use_ssl is None


def test_minio_public_use_ssl_parses_bool(monkeypatch) -> None:
    monkeypatch.setenv("MINIO_PUBLIC_USE_SSL", "true")
    assert Settings(_env_file=None).minio_public_use_ssl is True
