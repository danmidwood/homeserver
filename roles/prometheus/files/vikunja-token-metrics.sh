#!/usr/bin/env python3
"""Reports whether the Telegram bot's Vikunja API token works, and when it expires.

Vikunja will not issue an API token without an expiry date, so the credential
behind /nexttask always has a deadline, and it fails closed and quietly: the
bot keeps running, nothing restarts, and the 401 reaches only whoever next
types the command. The first token used here expired twelve days before anyone
noticed.

Validity is measured by making a real authenticated request rather than by
comparing the expiry date against the clock, so a token that was revoked, had
its permissions narrowed, or stopped being accepted for some other reason
counts as broken too.

The expiry date comes from Vikunja's own database, matched on token_last_eight
-- the column Vikunja keeps and indexes for exactly this purpose. The token
itself is stored only as a salted hash, so the last eight characters are the
one part of it that can be compared against the configured credential.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ENV_FILE = "/etc/telegram-bot/env"
POSTGRES_CONTAINER = "vikunja-postgres"
TEXTFILE_DIR = "/var/lib/node_exporter/textfile_collector"
METRICS_FILE = os.path.join(TEXTFILE_DIR, "vikunja_token.prom")


def read_env(path):
    values = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip()
    return values


def token_is_accepted(url, token):
    """True or False when Vikunja gave a verdict, None when it did not.

    A refused connection or a 502 says Vikunja is down, which is a different
    problem with its own alert. Reporting it as an invalid token would fire
    this alert every time the container restarts.
    """
    req = urllib.request.Request(
        url.rstrip("/") + "/api/v1/projects",
        headers={"Authorization": "Bearer " + token},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status == 200
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            return False
        print(f"unexpected status {e.code} from Vikunja", file=sys.stderr)
        return None
    except Exception as e:
        print(f"requesting Vikunja: {e}", file=sys.stderr)
        return None


def expiry_timestamp(last_eight):
    """Unix time the token expires, or None if it could not be read.

    expires_at is a naive column holding UTC, which is why it is given a zone
    before being converted rather than being trusted to the server's.
    """
    if not last_eight.isalnum():
        print(f"refusing to query for {last_eight!r}", file=sys.stderr)
        return None
    query = (
        "select extract(epoch from expires_at at time zone 'UTC')::bigint "
        f"from api_tokens where token_last_eight = '{last_eight}'"
    )
    try:
        out = subprocess.run(
            [
                "docker", "exec", POSTGRES_CONTAINER,
                "psql", "-U", "vikunja", "-d", "vikunja", "-t", "-A",
                "-v", "ON_ERROR_STOP=1", "-c", query,
            ],
            capture_output=True, text=True, timeout=30, check=True,
        ).stdout.split()
    except Exception as e:
        print(f"reading the token expiry from Postgres: {e}", file=sys.stderr)
        return None
    if len(out) != 1:
        print(f"{len(out)} tokens end in {last_eight}, expected exactly one", file=sys.stderr)
        return None
    return int(out[0])


def write_metrics(valid, expires):
    body = (
        "# HELP vikunja_token_valid Whether an authenticated request with the bot's Vikunja API token succeeded.\n"
        "# TYPE vikunja_token_valid gauge\n"
        f"vikunja_token_valid {1 if valid else 0}\n"
        "# HELP vikunja_token_expiry_timestamp_seconds Unix time the bot's Vikunja API token expires.\n"
        "# TYPE vikunja_token_expiry_timestamp_seconds gauge\n"
        f"vikunja_token_expiry_timestamp_seconds {expires}\n"
        "# HELP vikunja_token_check_timestamp_seconds Unix time of the last completed check of the token.\n"
        "# TYPE vikunja_token_check_timestamp_seconds gauge\n"
        f"vikunja_token_check_timestamp_seconds {int(time.time())}\n"
    )

    # Atomic write, for the reason the other collectors give: node_exporter must
    # never scrape a half-written file, and a temporary name ending in .prom
    # would itself be scraped.
    os.makedirs(TEXTFILE_DIR, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=TEXTFILE_DIR, suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(body)
        os.chmod(tmp, 0o644)
        os.replace(tmp, METRICS_FILE)
    except Exception:
        os.unlink(tmp)
        raise


def main():
    try:
        env = read_env(ENV_FILE)
    except OSError as e:
        print(f"reading {ENV_FILE}: {e}", file=sys.stderr)
        return 1

    url, token = env.get("VIKUNJA_URL", ""), env.get("VIKUNJA_TOKEN", "")
    if not url or not token:
        print("no Vikunja URL or token configured for the bot", file=sys.stderr)
        return 1

    valid = token_is_accepted(url, token)
    expires = expiry_timestamp(token[-8:])

    # Either being unknown leaves the previous file alone, on the same reasoning
    # the news collector gives: a check that could not be made says nothing
    # about the token, and a stale metric is caught by its own alert. Writing a
    # guess here would either raise a false alarm or clear a real one.
    if valid is None or expires is None:
        return 1

    write_metrics(valid, expires)
    return 0


if __name__ == "__main__":
    sys.exit(main())
