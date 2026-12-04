"""Target-guard tests and the loopback-only PostgreSQL regression for Actions."""
import os
import subprocess
import sys
import unittest
from unittest.mock import patch

from infrastructure.runtime.initialize_render_staging import connection_environment, initialize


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


def disposable_regression():
    # A complete, independent fixture. No Render URL or runner PG* overrides.
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(PGHOST="127.0.0.1", PGPORT="5432", PGDATABASE="deypay_staging",
               PGUSER="fixture_migrator", PGPASSWORD="disposable-migration-password",
               DATABASE_URL="postgresql://127.0.0.1:5432/deypay_staging")
    for _ in range(2):
        initialize(env)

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
