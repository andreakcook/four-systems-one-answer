"""Database connection and script runner.

Two ways to sign in, chosen by FSOA_AUTH:
    azure-cli (default)  Microsoft Entra token from `az account get-access-token`. No password exists.
    sql                  SQL login from FSOA_USER / FSOA_PASSWORD, for a local SQL Server container.

Settings come from the environment or a .env file in the repo root (see .env.example).
"""

from __future__ import annotations

import os
import re
import subprocess
import time
from pathlib import Path
from typing import Any, Iterable

import certifi
import pytds

ROOT = Path(__file__).resolve().parent.parent
SQL_DIR = ROOT / "sql"
TOKEN_RESOURCE = "https://database.windows.net/"

# Required for tables with indexed computed columns (period_start). Some drivers leave ARITHABORT off.
SESSION_SETTINGS = (
    "SET ANSI_NULLS, ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL, QUOTED_IDENTIFIER ON; "
    "SET NUMERIC_ROUNDABORT OFF;"
)
GO_LINE = re.compile(r"^\s*GO\s*$", re.IGNORECASE | re.MULTILINE)


class ConfigError(RuntimeError):
    """A required setting is missing or invalid."""


def load_env(path: Path = ROOT / ".env") -> None:
    """Read KEY=VALUE lines into os.environ without overriding values already set."""
    if not path.exists():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def _setting(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if not value:
        raise ConfigError(f"{name} is not set. Copy .env.example to .env and fill it in.")
    return value


def _azure_cli_token() -> str:
    try:
        result = subprocess.run(
            ["az", "account", "get-access-token", "--resource", TOKEN_RESOURCE, "--query", "accessToken", "-o", "tsv"],
            check=True,
            capture_output=True,
            text=True,
            timeout=60,
        )
    except FileNotFoundError as error:
        raise ConfigError("Azure CLI (az) is not installed. Install it, or set FSOA_AUTH=sql for a local container.") from error
    except subprocess.CalledProcessError as error:
        raise ConfigError(f"Could not get a database token. Run `az login` first. Azure CLI said: {error.stderr.strip()}") from error
    token = result.stdout.strip()
    if not token:
        raise ConfigError("Azure CLI returned an empty token. Run `az login` and try again.")
    return token


def connect(autocommit: bool = True, retries: int = 4, database: str | None = None) -> pytds.Connection:
    """Open a connection. Retries cover the free-tier database waking from auto-pause (up to a minute)."""
    load_env()
    server = _setting("FSOA_SERVER")
    database = database or _setting("FSOA_DATABASE", "fsoa")
    auth = os.environ.get("FSOA_AUTH", "azure-cli")
    kwargs: dict[str, Any] = {
        "dsn": server,
        "database": database,
        "port": int(os.environ.get("FSOA_PORT", "1433")),
        "autocommit": autocommit,
        "login_timeout": 90,
        "timeout": int(os.environ.get("FSOA_QUERY_TIMEOUT", "600")),
        "appname": "four-systems-one-answer",
    }
    if auth == "azure-cli":
        token = _azure_cli_token()
        kwargs.update(access_token_callable=lambda: token, cafile=certifi.where(), validate_host=True)
    elif auth == "sql":
        kwargs.update(user=_setting("FSOA_USER"), password=_setting("FSOA_PASSWORD"))
        if os.environ.get("FSOA_ENCRYPT", "no").lower() == "yes":
            kwargs.update(cafile=certifi.where(), validate_host=False)
    else:
        raise ConfigError(f"FSOA_AUTH must be 'azure-cli' or 'sql', not {auth!r}.")

    last_error: Exception | None = None
    for attempt in range(1, retries + 1):
        try:
            connection = pytds.connect(**kwargs)
            with connection.cursor() as cursor:
                cursor.execute(SESSION_SETTINGS)
            return connection
        except (pytds.OperationalError, OSError, TimeoutError) as error:
            last_error = error
            if attempt < retries:
                time.sleep(15 * attempt)
    raise ConnectionError(f"Could not connect to {server}/{database} after {retries} tries: {last_error}") from last_error


def split_batches(script: str) -> list[str]:
    """Split a T-SQL script on GO lines, the way sqlcmd and SSMS do."""
    return [batch.strip() for batch in GO_LINE.split(script) if batch.strip()]


def run_script(connection: pytds.Connection, path: Path) -> int:
    batches = split_batches(path.read_text(encoding="utf-8"))
    with connection.cursor() as cursor:
        for number, batch in enumerate(batches, start=1):
            try:
                cursor.execute(batch)
                while cursor.nextset():
                    pass
            except Exception as error:
                raise RuntimeError(f"{path.name}, batch {number}: {error}") from error
    return len(batches)


def query(connection: pytds.Connection, sql: str, params: Iterable[Any] | dict[str, Any] | None = None) -> list[dict[str, Any]]:
    with connection.cursor() as cursor:
        cursor.execute(sql, params)
        if cursor.description is None:
            return []
        columns = [column[0] for column in cursor.description]
        return [dict(zip(columns, row)) for row in cursor.fetchall()]


def scalar(connection: pytds.Connection, sql: str, params: Iterable[Any] | dict[str, Any] | None = None) -> Any:
    with connection.cursor() as cursor:
        cursor.execute(sql, params)
        row = cursor.fetchone()
        return None if row is None else row[0]
