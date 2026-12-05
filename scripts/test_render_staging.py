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

    # PG16 creates the ADMIN-only edges itself. They confer membership even
    # before the role creator can inherit or SET ROLE to either capability.
    if query("""SELECT count(*) = 4 AND bool_and(m.admin_option AND NOT m.inherit_option AND NOT m.set_option
            AND m.grantor = 'postgres'::regrole AND pg_has_role(current_user, r.oid, 'MEMBER'))
        FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid WHERE m.member = current_user::regrole
          AND r.rolname IN ('deypay_ledger_poster','deypay_ledger_evidence','deypay_ledger_reader',
                            'deypay_ledger_controller')""") != "t":
        raise AssertionError("Missing PG16 role-creator memberships")
    expect_preflight_refusal("Migration login holds both ledger owner and runtime memberships")
    if query("SELECT to_regclass('public._sqlx_migrations') IS NULL") != "t":
        raise AssertionError("Preflight wrote migration history")

    # Only the disposable provider account removes these fixture grants. Keep
    # all eight documented owner memberships and the installed database.
    query("""REVOKE deypay_auth, deypay_ledger_poster, deypay_ledger_evidence, deypay_ledger_controller,
        deypay_ledger_reader, deypay_wallet_provisioner, deypay_provider_worker, deypay_provider_webhooks,
        deypay_custody_signer, deypay_custody_controller, deypay_deposit_processor, deypay_deposit_observer,
        deypay_withdrawal_executor, deypay_withdrawal_verifier FROM fixture_migrator""", provider)
    query("ALTER ROLE fixture_migrator NOCREATEROLE", provider)
    initialize(env)
    history_query = "SELECT version, checksum, installed_on, success FROM public._sqlx_migrations ORDER BY version"
    history = query(history_query)
    # Replay the observed PG16 creator edges on the already-migrated fixture
    # and exercise the original ledger check independently of the preflight.
    query("""GRANT deypay_ledger_poster, deypay_ledger_evidence, deypay_ledger_controller, deypay_ledger_reader
        TO fixture_migrator WITH ADMIN TRUE, INHERIT FALSE, SET FALSE""", provider)
    expect_grants_refusal("Runtime ledger logins must not act as deypay_ledger_owner")
    query("""REVOKE deypay_ledger_poster, deypay_ledger_evidence, deypay_ledger_controller,
        deypay_ledger_reader FROM fixture_migrator""", provider)
    initialize(env)
    if query(history_query) != history:
        raise AssertionError("Retry changed installed migration history")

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

    # Each later module must refuse its own owner/runtime conflict. Check the
    # preflight and the actual grant sequence separately to keep them aligned.
    for capability, owner in (("deypay_wallet_provisioner", "deypay_wallet_owner"),
                              ("deypay_app", "deypay_payments_owner"),
                              ("deypay_provider_worker", "deypay_provider_owner"),
                              ("deypay_custody_signer", "deypay_custody_owner"),
                              ("deypay_deposit_processor", "deypay_deposits_owner"),
                              ("deypay_withdrawal_executor", "deypay_withdrawals_owner")):
        query(f"GRANT {capability} TO fixture_migrator WITH ADMIN TRUE, INHERIT FALSE, SET FALSE", provider)
        expect_preflight_refusal("Migration login holds both module owner and application or worker memberships")
        expect_grants_refusal(f"Runtime logins must not act as {owner}")
        query(f"REVOKE {capability} FROM fixture_migrator", provider)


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

    query(f"GRANT EXECUTE ON FUNCTION {binary}, {textual} TO fixture_migrator", provider)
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

    query(f"GRANT EXECUTE ON FUNCTION {binary} TO fixture_migrator WITH GRANT OPTION", provider)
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
               PGUSER="fixture_migrator", PGPASSWORD="disposable-migration-password",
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
