"""Deploy every numbered script in sql/ in order. Safe to run again: each script is re-runnable.

    python -m fsoa.deploy                       # what a client database gets
    python -m fsoa.deploy --with-dev-helpers    # sample-data databases only: adds the dev schema's
                                                # reset and history procedures, and flags the database
"""

from __future__ import annotations

import argparse
import os
import sys

from fsoa.db import SQL_DIR, connect, load_env, run_script

DEV_HELPERS = SQL_DIR / "dev" / "dev_helpers.sql"


def ensure_database() -> None:
    """Local SQL Server container only: create the database if it is missing.
    Azure SQL databases are created in Azure (see docs/azure-setup.md), never from here."""
    load_env()
    if os.environ.get("FSOA_AUTH") != "sql" or os.environ.get("FSOA_CREATE_DB", "no").lower() != "yes":
        return
    name = os.environ.get("FSOA_DATABASE", "fsoa")
    with connect(database="master") as connection, connection.cursor() as cursor:
        cursor.execute("IF DB_ID(%s) IS NULL BEGIN DECLARE @sql NVARCHAR(300) = N'CREATE DATABASE ' + QUOTENAME(%s); EXEC (@sql); END;",
                       (name, name))


def deploy(with_dev_helpers: bool = False) -> list[tuple[str, int]]:
    scripts = sorted(SQL_DIR.glob("[0-9][0-9]_*.sql"))
    if not scripts:
        raise FileNotFoundError(f"No numbered scripts in {SQL_DIR}")
    if with_dev_helpers:
        scripts.append(DEV_HELPERS)
    ensure_database()
    applied = []
    with connect() as connection:
        for path in scripts:
            applied.append((path.name, run_script(connection, path)))
    return applied


def main() -> int:
    parser = argparse.ArgumentParser(description="Deploy the database objects.")
    parser.add_argument("--with-dev-helpers", action="store_true",
                        help="also deploy sql/dev/dev_helpers.sql (sample-data databases only)")
    args = parser.parse_args()
    for name, batches in deploy(with_dev_helpers=args.with_dev_helpers):
        print(f"  {name}: {batches} batches")
    print("Deploy complete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
