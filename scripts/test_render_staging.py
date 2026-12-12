"""Target-guard tests and the loopback-only PostgreSQL regression for Actions."""
import os
import subprocess
import sys
import unittest
from unittest.mock import patch

from infrastructure.runtime.initialize_render_staging import connection_environment, initialize, psql_failure_detail


class StagingConnectionTests(unittest.TestCase):
    url = "postgresql://fixture:encoded%40%2F%3A@fixture.region-postgres.render.com/deypay_staging"

    @patch.dict(os.environ, {"HOME": "/tmp", "PGHOSTADDR": "untrusted", "PGSERVICE": "untrusted"})
    def test_both_clients_use_verified_tls_and_one_target(self):
        env = connection_environment(self.url + "?sslmode=require")
        self.assertEqual(env["PGPASSWORD"], "encoded@/:")
        self.assertEqual(env["PGUSER"], "fixture")
        self.assertEqual(env["PGSSLMODE"], "verify-full")
        self.assertEqual(env["PGDATABASE"], "deypay_staging")
        self.assertEqual(env["DATABASE_URL"], f"postgresql://{env['PGHOST']}:5432/deypay_staging?sslmode=verify-full")
        self.assertNotIn("PGHOSTADDR", env)
        self.assertNotIn("PGSERVICE", env)

    def test_rejects_wrong_targets_or_overrides_before_connecting(self):
        for url in ("", self.url.replace("/deypay_staging", "/production"),
                    self.url.replace(".render.com", ".render.com.invalid"),
                    self.url + "?dbname=production", self.url + "?host=other",
                    self.url + "?sslmode=disable", self.url + "?sslmode=require&sslmode=disable",
                    self.url.replace("encoded%40%2F%3A", "%00")):
            with self.subTest(url=url), self.assertRaises(SystemExit):
                connection_environment(url)

    def test_only_repository_assertions_and_numeric_locations_reach_the_log(self):
        location = "infrastructure/postgres/ledger-grants.psql:287"
        condition = "Runtime roles may execute only their ledger interface"
        private = "postgresql://private:secret@example.invalid/db"
        message = f"psql:{location}: ERROR:  {condition}: {private}\nDETAIL: {private}"
        self.assertEqual(psql_failure_detail(message), f" at {location} ({condition})")
        unknown = f"psql:{location}: ERROR:  {private}\nCONTEXT:  PL/pgSQL function inline_code_block line 64 at IF"
        self.assertEqual(psql_failure_detail(unknown), f" at {location} (PL/pgSQL block line 64)")
        self.assertEqual(psql_failure_detail(f"psql:infrastructure/postgres/not-a-script.psql:1: ERROR: {private}"), "")
        self.assertEqual(psql_failure_detail(f"psql: error: {private}"), "")


def check_ledger_installation(env):
    database = ["sh", "infrastructure/runtime/database.sh"]
    provider = {**env, "PGUSER": "postgres", "PGPASSWORD": "disposable-test-password"}

    def query(sql, connection=env):
        return subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1"], input=sql, env=connection,
                              text=True, stdout=subprocess.PIPE, check=True).stdout.strip()

    def expect_grants_refusal(condition):
        result = subprocess.run([*database, "grants"], env=env, text=True, capture_output=True)
        detail = psql_failure_detail(result.stderr)
        if not result.returncode or not detail.endswith(f"({condition})"):
            raise AssertionError(f"Expected {condition}. Got {detail}")
        print(f"Expected grant refusal{detail}", flush=True)

    def expect_preflight_refusal(condition):
        try:
            initialize(env)
        except SystemExit as error:
            if f"({condition})" not in str(error):
                raise
        else:
            raise AssertionError("Preflight accepted conflicting migration login")

    # Both server versions generate the 18 bootstrap edges themselves.
    # The ten usable owner roles and raw memberships must survive both runs.
    memberships = """SELECT roleid,grantor,admin_option,inherit_option,set_option FROM pg_auth_members
                     WHERE member = current_user::regrole ORDER BY roleid,grantor"""
    if query("""SELECT count(*) FILTER (WHERE admin_option AND NOT inherit_option AND NOT set_option
                    AND grantor = 'postgres'::regrole) = 18
                AND count(*) FILTER (WHERE inherit_option AND set_option) = 10
                FROM pg_auth_members WHERE member = current_user::regrole""") != "t":
        raise AssertionError("Expected the Render 18 creator and ten owner memberships")
    edges = query(memberships)
    initialize(env)
    history_query = "SELECT version, checksum, installed_on, success FROM public._sqlx_migrations ORDER BY version"
    ownership_query = """SELECT n.nspname,c.relname,n.nspowner,c.relowner FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN
        ('ledger','operations','payments','wallets','integrations','custody','deposits','withdrawals','identity','audit')
        ORDER BY n.nspname,c.relname"""
    history, objects = query(history_query), query(ownership_query)
    expected_versions = sorted(name.split("_", 1)[0] for name in os.listdir("backend/migrations") if name.endswith(".sql"))
    installed = [line.split("|") for line in history.splitlines()]
    if [row[0] for row in installed] != expected_versions or any(row[-1] != "t" for row in installed) or not objects:
        raise AssertionError("Expected the migrated staging objects")
    initialize(env)
    if query(history_query) != history or query(ownership_query) != objects or query(memberships) != edges:
        raise AssertionError("Retry changed migration history, object ownership or administrator memberships")

    # Standalone grant SQL without the checked session helper remains strict.
    strict = subprocess.run(["psql", "-X", "-v", "ON_ERROR_STOP=1", "-f",
                             "infrastructure/postgres/ledger-grants.psql"], env=env, capture_output=True, text=True)
    if not strict.returncode or "Runtime ledger logins must not act as deypay_ledger_owner" not in strict.stderr:
        raise AssertionError("Unclassified role creator passed the strict ledger installation")
    query("CREATE ROLE fixture_bridge; CREATE ROLE fixture_separate_login LOGIN", provider)
    unsafe_path = "Staging administrator has a non-bootstrap path to a runtime role"
    unsafe_delegation = "Untrusted role can reach the staging administrator, an owner, or runtime delegation"
    for change, restore, condition in (
        ("GRANT fixture_bridge TO deypay_staging_user",
         "REVOKE fixture_bridge FROM deypay_staging_user", "Staging administrator has an unreviewed role membership"),
        ("GRANT deypay_ledger_reader TO fixture_bridge WITH ADMIN TRUE; SET ROLE fixture_bridge; "
         "GRANT deypay_ledger_reader TO deypay_staging_user WITH ADMIN TRUE, INHERIT FALSE, SET FALSE",
         "SET ROLE fixture_bridge; REVOKE deypay_ledger_reader FROM deypay_staging_user; RESET ROLE; "
         "REVOKE deypay_ledger_reader FROM fixture_bridge", unsafe_path),
        ("GRANT deypay_ledger_reader TO deypay_staging_user WITH SET TRUE",
         "GRANT deypay_ledger_reader TO deypay_staging_user WITH SET FALSE", unsafe_path),
        ("GRANT deypay_wallet_provisioner TO deypay_staging_user WITH INHERIT TRUE",
         "GRANT deypay_wallet_provisioner TO deypay_staging_user WITH INHERIT FALSE", unsafe_path),
        ("GRANT deypay_ledger_poster TO fixture_bridge WITH SET FALSE, INHERIT TRUE; "
         "GRANT fixture_bridge TO deypay_staging_user WITH SET TRUE, INHERIT FALSE",
         "REVOKE fixture_bridge FROM deypay_staging_user; REVOKE deypay_ledger_poster FROM fixture_bridge", unsafe_path),
        ("GRANT deypay_staging_user TO fixture_bridge WITH ADMIN TRUE, SET FALSE, INHERIT FALSE; "
         "GRANT fixture_bridge TO fixture_separate_login",
         "REVOKE fixture_bridge FROM fixture_separate_login; REVOKE deypay_staging_user FROM fixture_bridge", unsafe_delegation),
        ("GRANT deypay_custody_owner TO fixture_bridge WITH INHERIT FALSE, SET FALSE",
         "REVOKE deypay_custody_owner FROM fixture_bridge", unsafe_delegation),
        ("GRANT deypay_ledger_evidence TO fixture_bridge; "
         "GRANT fixture_bridge TO fixture_separate_login WITH ADMIN TRUE, SET FALSE, INHERIT FALSE",
         "REVOKE fixture_bridge FROM fixture_separate_login; REVOKE deypay_ledger_evidence FROM fixture_bridge", unsafe_delegation),
    ):
        query(change, provider)
        expect_preflight_refusal(condition)
        query(restore, provider)
    if query(memberships) != edges:
        raise AssertionError("Adversarial cases failed to restore the fixture")

    query("""WITH person AS (
            INSERT INTO identity.users(email,status) VALUES ('operator@example.invalid','REGISTERED') RETURNING id)
        INSERT INTO ledger.operator_logins(login_name,user_id,approval_reference)
        SELECT 'deypay_staging_user',id,'disposable-fixture' FROM person""", provider)
    expect_preflight_refusal("Staging administrator is bound to a financial operator")
    query("""UPDATE ledger.operator_logins SET revoked_at = now(), revoked_by = current_user
             WHERE login_name = 'deypay_staging_user' AND revoked_at IS NULL""", provider)

    query("""CREATE ROLE fixture_conflicting_login LOGIN;
        GRANT deypay_ledger_poster, deypay_ledger_evidence TO fixture_conflicting_login""", provider)
    expect_grants_refusal("A login must not hold both the poster and evidence roles")
    query("REVOKE deypay_ledger_evidence FROM fixture_conflicting_login", provider)
    query("GRANT EXECUTE ON FUNCTION ledger.session_operator() TO deypay_provider_webhooks", provider)
    expect_grants_refusal("Runtime roles may execute only their ledger interface")
    query("REVOKE EXECUTE ON FUNCTION ledger.session_operator() FROM deypay_provider_webhooks", provider)
    query("GRANT UPDATE (status) ON ledger.accounts TO deypay_ledger_reader", provider)
    expect_grants_refusal("A runtime role can write ledger tables directly")
    query("REVOKE UPDATE (status) ON ledger.accounts FROM deypay_ledger_reader", provider)

    # Separate worker logins still cannot combine incompatible module duties.
    for first, second, module, condition in (
        ("deypay_wallet_provisioner", "deypay_ledger_poster", "wallet", "record deposit addresses"),
        ("deypay_provider_webhooks", "deypay_provider_worker", "provider", "separate"),
        ("deypay_custody_signer", "deypay_custody_controller", "custody", "separate"),
        ("deypay_deposit_processor", "deypay_deposit_observer", "deposit", "separate"),
        ("deypay_withdrawal_executor", "deypay_withdrawal_verifier", "withdrawal", "separate"),
    ):
        query(f"GRANT {first}, {second} TO fixture_separate_login", provider)
        result = subprocess.run([*database, "grants"], env=env, capture_output=True, text=True)
        detail = psql_failure_detail(result.stderr)
        if not result.returncode or f"/{module}-grants.psql:" not in detail or condition not in detail.lower():
            raise AssertionError(f"Expected {module} membership refusal. Got {detail}")
        query(f"REVOKE {first}, {second} FROM fixture_separate_login", provider)


def check_provider_owned_hmac(env):
    # Only the disposable provider account prepares ACL fixtures. All
    # initialization and grant attempts use the non-superuser migration login.
    provider = {**env, "PGUSER": "postgres", "PGPASSWORD": "disposable-test-password"}
    psql = ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose"]
    binary = "auth_crypto.hmac(bytea,bytea,text)"
    textual = "auth_crypto.hmac(text,text,text)"

    def query(sql, connection=env):
        return subprocess.run(psql, input=sql, env=connection, text=True,
                              stdout=subprocess.PIPE, check=True).stdout.strip()

    def check_grants(expected_error=None):
        result = subprocess.run([*psql, "-f", "infrastructure/postgres/auth-grants.psql"],
                                env=env, text=True, capture_output=True)
        if expected_error:
            if not result.returncode or expected_error not in result.stderr:
                raise AssertionError(f"Expected grant refusal: {expected_error}. {result.stderr}")
        elif result.returncode or "01007:" in result.stderr:
            raise AssertionError(f"Unexpected grant failure or privilege-not-granted warning: {result.stderr}")

    query(f"GRANT EXECUTE ON FUNCTION {binary}, {textual} TO deypay_staging_user", provider)
    functions = f"FROM pg_proc WHERE oid IN ('{binary}'::regprocedure, '{textual}'::regprocedure)"
    if query(f"""SELECT count(*) = 2 AND bool_and(proowner = 'postgres'::regrole
        AND NOT pg_has_role(current_user, proowner, 'MEMBER')
        AND has_function_privilege('public', oid, 'EXECUTE')
        AND has_function_privilege(current_user, oid, 'EXECUTE')
        AND NOT has_function_privilege(current_user, oid, 'EXECUTE WITH GRANT OPTION'))
        {functions}""") != "t":
        raise AssertionError("Fixture must have provider-owned HMAC and no migration grant option")
    acl_query = f"SELECT oid, proowner, proacl {functions} ORDER BY oid"
    original = query(acl_query)
    check_grants()
    initialize(env)
    if query(acl_query) != original:
        raise AssertionError("Managed HMAC ownership or ACL changed on retry")
    if query("""SET ROLE deypay_auth_owner;
        SELECT octet_length(auth_crypto.hmac('data'::bytea,'key'::bytea,'sha256')) = 32""") != "t":
        raise AssertionError("Authentication definer cannot execute binary HMAC")

    query("GRANT USAGE ON SCHEMA auth_crypto TO PUBLIC", provider)
    check_grants("Unsafe auth_crypto schema privileges")
    query("REVOKE USAGE ON SCHEMA auth_crypto FROM PUBLIC", provider)
    query("""CREATE ROLE fixture_worker LOGIN NOINHERIT;
        GRANT CONNECT ON DATABASE deypay_staging TO fixture_worker;
        GRANT deypay_auth_owner TO fixture_worker WITH INHERIT FALSE, SET TRUE""", provider)
    check_grants("Unexpected role can reach auth_crypto")
    query("REVOKE deypay_auth_owner FROM fixture_worker", provider)
    query("GRANT pg_read_all_data TO fixture_worker WITH INHERIT TRUE, SET FALSE", provider)
    check_grants("Unexpected role can reach auth_crypto")
    query("REVOKE pg_read_all_data FROM fixture_worker", provider)

    # The text overload still has PUBLIC EXECUTE and the migrator can call
    # both. Neither fact can supply the definer's missing binary permission.
    query(f"REVOKE EXECUTE ON FUNCTION {binary} FROM PUBLIC", provider)
    query("REVOKE USAGE ON SCHEMA auth_crypto FROM deypay_auth_owner", provider)
    check_grants("Authentication owner needs binary HMAC EXECUTE")
    if query("SELECT has_schema_privilege('deypay_auth_owner','auth_crypto','USAGE')") != "f":
        raise AssertionError("Failed authentication grants did not roll back")

    query(f"GRANT EXECUTE ON FUNCTION {binary} TO deypay_staging_user WITH GRANT OPTION", provider)
    text_acl = query(f"SELECT proacl FROM pg_proc WHERE oid = '{textual}'::regprocedure")
    initialize(env)
    check_grants()
    if query(f"""SELECT count(*) = 1 FROM pg_proc p, aclexplode(p.proacl) a
        WHERE p.oid = '{binary}'::regprocedure AND a.grantee = 'deypay_auth_owner'::regrole
          AND a.privilege_type = 'EXECUTE' AND NOT a.is_grantable""") != "t":
        raise AssertionError("Missing narrow, explicit HMAC grant")
    if query(f"SELECT proacl FROM pg_proc WHERE oid = '{textual}'::regprocedure") != text_acl:
        raise AssertionError("The unused text HMAC overload was modified")


def disposable_regression():
    # A complete, independent fixture. No Render URL or runner PG* overrides.
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(PGHOST="127.0.0.1", PGPORT="5432", PGDATABASE="deypay_staging",
               PGUSER="deypay_staging_user", PGPASSWORD="disposable-migration-password",
               DATABASE_URL="postgresql://127.0.0.1:5432/deypay_staging")
    check_ledger_installation(env)
    check_provider_owned_hmac(env)

    for db in ("postgres", "deypay_staging"):
        if db == "deypay_staging":
            subprocess.run(["psql", "-X", "-v", "ON_ERROR_STOP=1", "-c",
                            "INSERT INTO integrations.provider_environment(environment) VALUES ('production')"],
                           env=env, check=True)
        try:
            initialize({**env, "PGDATABASE": db})
        except SystemExit as error:
            if not str(error).startswith("Check staging target and database privileges failed"):
                raise
        else:
            raise AssertionError("Preflight accepted the wrong database or production declaration")


if __name__ == "__main__" and sys.argv[1:] == ["--disposable"]:
    disposable_regression()
