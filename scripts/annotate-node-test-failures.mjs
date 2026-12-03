// Publishes failing Node test-runner tests from a captured TAP report as
// GitHub annotations, so a failed frontend run can be diagnosed from the
// check-run annotations (readable without log access). Used only when the
// frontend test step fails.
import { existsSync, readFileSync } from "node:fs";

const file = process.argv[2];
if (!file || !existsSync(file)) process.exit(0);
const lines = readFileSync(file, "utf8").replaceAll("\r", "").split("\n");
const data = (text) => text.replaceAll("%", "%25").replaceAll("\n", "%0A");
const property = (text) => data(text).replaceAll(":", "%3A").replaceAll(",", "%2C");

let published = 0;
for (let index = 0; index < lines.length && published < 30; index += 1) {
  const failed = /^(\s*)not ok \d+ - (.*)$/.exec(lines[index]);
  if (!failed) continue;
  // The YAML diagnostics follow, indented two more spaces, between --- and ...
  const indent = `${failed[1]}  `;
  const block = [];
  let where = "";
  for (let next = index + 1; next < lines.length && block.length < 40; next += 1) {
    const line = lines[next];
    if (line === `${indent}...`) break;
    if (line === `${indent}---`) continue;
    const at = /^\s*location: '(?:.*\/)?(frontend\/[^:']+|tests\/[^:']+):(\d+):(\d+)'$/.exec(line);
    if (at) where = `file=${property(at[1].startsWith("frontend/") ? at[1] : `frontend/${at[1]}`)},line=${at[2]},`;
    block.push(line.slice(indent.length));
  }
  // A failing file is also reported as a whole; its subtests carry the detail.
  if (block.some(line => line.startsWith("failureType: 'subtestsFailed'"))) continue;
  console.log(`::error ${where}title=${property(failed[2].slice(0, 120))}::${data(block.join("\n").slice(0, 3000))}`);
  published += 1;
}
