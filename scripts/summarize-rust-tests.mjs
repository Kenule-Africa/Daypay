// Publishes every cargo test binary's result line from a captured cargo log
// as one notice annotation, so the tests that ran (and those ignored or
// filtered out) are on record in the check-run annotations without log access.
import { existsSync, readFileSync } from "node:fs";

const file = process.argv[2];
if (!file || !existsSync(file)) process.exit(0);
const lines = readFileSync(file, "utf8").replaceAll("\r", "").split("\n");
const data = (text) => text.replaceAll("%", "%25").replaceAll("\n", "%0A");

const results = [];
let target = null;
let passed = 0;
let failed = 0;
let ignored = 0;
for (const line of lines) {
  const running = /^\s+Running (.+) \((?:.*[/\\])?([^/\\]+?)-[0-9a-f]+(?:\.exe)?\)$/.exec(line);
  const doctests = /^\s+Doc-tests (\S+)$/.exec(line);
  if (running) target = `${running[2]} ${running[1]}`;
  if (doctests) target = `${doctests[1]} doc-tests`;
  const result = /^test result: (\w+)\. (\d+) passed; (\d+) failed; (\d+) ignored; \d+ measured; (\d+) filtered out/.exec(line);
  if (result) {
    passed += Number(result[2]);
    failed += Number(result[3]);
    ignored += Number(result[4]);
    results.push(
      `${target ?? "unknown target"}: ${result[1]}, ${result[2]} passed, ${result[3]} failed, ${result[4]} ignored, ${result[5]} filtered out`,
    );
    target = null;
  }
}
if (results.length > 0) {
  const heading = `${passed} passed, ${failed} failed, ${ignored} ignored across ${results.length} test binaries`;
  console.log(`::notice title=Rust test results::${data([heading, ...results].join("\n"))}`);
}
