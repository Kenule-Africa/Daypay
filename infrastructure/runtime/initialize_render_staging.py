"""Initialize the owner-confirmed Render database from the repository root."""
import os
from pathlib import Path
import re
import subprocess
from urllib.parse import unquote, urlsplit


def psql_failure_detail(stderr):
    # The server can put identifiers, record values or credentials anywhere in
    # its diagnostics. Emit only checked-in assertion text and numeric locations.
    error = re.search(r"^psql:(infrastructure/postgres/[a-z-]+\.psql):(\d{1,6}): ERROR: +([^\r\n]*)",
                      stderr, re.M)
    if not error:
        return ""
    path = Path(error[1])
    if not path.is_file():
        return ""
    detail = f" at {error[1]}:{error[2]}"
    # A checked helper can raise inside the calling grant/preflight block.
    source = path.read_text(encoding="utf-8")
    if "pg_temp.checked_staging_admin()" in source:
        source += path.with_name("staging-admin.psql").read_text(encoding="utf-8")
    for template in re.findall(r"\bRAISE EXCEPTION\s+'([^'\n]+)'", source):
        if template == error[3] or (template.endswith(": %") and error[3].startswith(template[:-1])):
            return f"{detail} ({template.removesuffix(': %')})"
    for prefix, condition in (("permission denied for ", "insufficient PostgreSQL privilege"),
                              ("must be owner of ", "object ownership required"),
                              ("must be able to SET ROLE ", "owner role cannot be assumed")):
        if error[3].startswith(prefix):
            detail += f" ({condition})"
            break
    context = re.search(r"^CONTEXT: +PL/pgSQL function inline_code_block line (\d{1,5}) at ",
                        stderr[error.end():], re.M)
    return f"{detail} (PL/pgSQL block line {context[1]})" if context else detail


def connection_environment(secret):
    # Rebuild both targets from the same fields. Never forward URI options that
    # could redirect one client, select another database or weaken TLS.
    try:
        url = urlsplit(secret)
        if (not secret.isascii() or any(ord(c) <= 32 or ord(c) == 127 for c in secret)
                or url.scheme not in ("postgres", "postgresql")
                or not re.fullmatch(r"(?:[a-z0-9-]+\.)+render\.com", url.hostname or "")
                or url.port not in (None, 5432) or url.path != "/deypay_staging"
                or url.fragment or url.query not in ("", "sslmode=require", "sslmode=verify-full")
                or not url.username or not url.password):
            raise ValueError
        user, password = (unquote(value, errors="strict") for value in (url.username, url.password))
        if any(not c.isprintable() for c in user + password):
            raise ValueError
    except ValueError:
        raise SystemExit("Check the external Render staging URL, credentials, database name and TLS options.") from None

    return {
        "PATH": os.environ["PATH"], "HOME": os.environ["HOME"],
        "PGHOST": url.hostname, "PGPORT": "5432", "PGDATABASE": "deypay_staging",
        "PGUSER": user, "PGPASSWORD": password, "PGCONNECT_TIMEOUT": "10",
        "PGSSLMODE": "verify-full", "PGSSLROOTCERT": "/etc/ssl/certs/ca-certificates.crt",
        "DATABASE_URL": f"postgresql://{url.hostname}:5432/deypay_staging?sslmode=verify-full",
    }


def initialize(env):
    def run(label, *args):
        print(label, flush=True)
        result = subprocess.run(args, env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, encoding="utf-8", errors="replace")
        if result.returncode:
            raise SystemExit(f"{label} failed{psql_failure_detail(result.stderr)}. See deployment guide §4.")
        return result.stdout

    psql = ("psql", "-X", "--no-password", "--set=ON_ERROR_STOP=1", "-f")
    database = ("sh", "infrastructure/runtime/database.sh")
    run("Check staging target and database privileges", *psql, "infrastructure/postgres/staging-preflight.psql")
    history = run("Apply migrations and inspect SQLx history", *database, "migrate")
    # SQLx 0.8.6 info reports pending/checksum differences on stdout, even on
    # exit 0. Require an installed entry for every checked-out forward migration.
    expected = sorted(int(path.name.split("_", 1)[0]) for path in Path("backend/migrations").glob("*.sql")
                      if not path.name.endswith(".down.sql"))
    installed = [int(match[1]) for match in re.finditer(r"^(\d+)/installed (?!\(different checksum\)).+$", history, re.M)]
    if not expected or installed != expected:
        raise SystemExit("SQLx migration history does not match this revision.")
    print(f"SQLx verified {len(installed)} installed migrations through version {installed[-1]}.", flush=True)
    run("Apply grants and check runtime role boundaries", *database, "grants")
    run("Seed stablecoin registry", *database, "registry")
    run("Verify registry and financial gates", *psql, "infrastructure/postgres/staging-verify.psql")
    print("Staging initialization verified.")


if __name__ == "__main__":
    initialize(connection_environment(os.environ.pop("RENDER_STAGING_DATABASE_URL", "")))
