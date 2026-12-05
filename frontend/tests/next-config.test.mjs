import assert from "node:assert/strict";
import { test } from "node:test";
import { edgeRewrites } from "../next.config.mjs";

test("without an ingress, the edge proxy keeps the browser on one origin", () => {
  const rewrites = edgeRewrites({
    DEYPAY_EDGE_PROXY: "1",
    API_BASE_URL: "https://api.example.test",
    DEYPAY_AUTH_BASE_URL: "https://auth.example.test",
  });
  const to = source => rewrites.find(rule => rule.source === source)?.destination;
  for (const path of ["login", "refresh", "logout", "forgot-password", "reset-password", "sessions", "sessions/:id"]) {
    assert.equal(to(`/api/v1/auth/${path}`), `https://auth.example.test/api/v1/auth/${path}`, path);
  }
  assert.equal(to("/api/:path*"), "https://api.example.test/api/:path*");
  // Credential paths are matched before the general API rule.
  assert.ok(rewrites.findIndex(rule => rule.source === "/api/v1/auth/login") < rewrites.findIndex(rule => rule.source === "/api/:path*"));
});

test("the edge proxy is off by default and refuses insecure or ambiguous origins", () => {
  assert.deepEqual(edgeRewrites({}), []);
  assert.deepEqual(edgeRewrites({ API_BASE_URL: "https://api.example.test" }), []);
  for (const env of [
    { API_BASE_URL: "https://api.example.test", DEYPAY_AUTH_BASE_URL: "https://api.example.test/" },
    { API_BASE_URL: "http://api.example.test", DEYPAY_AUTH_BASE_URL: "https://auth.example.test" },
    { API_BASE_URL: "https://api.example.test/prefix", DEYPAY_AUTH_BASE_URL: "https://auth.example.test" },
    { API_BASE_URL: "https://user:pw@api.example.test", DEYPAY_AUTH_BASE_URL: "https://auth.example.test" },
    { API_BASE_URL: "https://api.example.test" },
  ]) {
    assert.throws(() => edgeRewrites({ DEYPAY_EDGE_PROXY: "1", ...env }), /HTTPS origins/);
  }
});
