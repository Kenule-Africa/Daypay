import assert from "node:assert/strict";
import { test } from "node:test";
import { edgeRewrites } from "../next.config.mjs";

test("one HTTPS origin receives all API requests including verifier routes", () => {
  assert.deepEqual(edgeRewrites({ DEYPAY_EDGE_PROXY: "1", API_BASE_URL: "https://api.example.test" }),
    [{source: "/api/:path*", destination: "https://api.example.test/api/:path*"}]);
});
test("edge proxy requires an unambiguous HTTPS origin", () => {
  assert.deepEqual(edgeRewrites({}), []);
  for (const API_BASE_URL of [undefined, "http://api.test", "https://api.test/path", "https://user:pw@api.test", "https://api.test/#fragment"]) {
    assert.throws(() => edgeRewrites({DEYPAY_EDGE_PROXY: "1", API_BASE_URL}));
  }
});
