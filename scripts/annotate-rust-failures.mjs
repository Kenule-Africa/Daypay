// Publishes compiler errors and test panics from a captured cargo log as
// GitHub annotations, so a failed run can be diagnosed from the check-run
// annotations (readable without log access). Used only when a CI step fails.
import { existsSync, readFileSync } from "node:fs";

const file = process.argv[2];
if (!file || !existsSync(file)) process.exit(0);
const lines = readFileSync(file, "utf8").replaceAll("\r", "").split("\n");
const data = (text) => text.replaceAll("%", "%25").replaceAll("\n", "%0A");
const property = (text) => data(text).replaceAll(":", "%3A").replaceAll(",", "%2C");
// Cargo runs in backend/, so its paths are relative to it.
const location = (file, line, column) =>
  `file=${property(`backend/${file}`)},line=${line}${column ? `,col=${column}` : ""}`;

let published = 0;
for (let index = 0; index < lines.length && published < 30; index += 1) {
  const compiler = /^error(\[\w+\])?: (.*)$/.exec(lines[index]);
  // Recent toolchains print the thread id: "thread 'name' (1234) panicked at …".
  const panic = /^thread '(.+?)'(?: \(\d+\))? panicked at (.+):(\d+):(\d+):$/.exec(lines[index]);
  if (compiler && !/^(could not compile|aborting due to|test failed|\d+ targets? failed)/.test(compiler[2])) {
    const block = [];
    let at = null;
    for (let next = index; next < lines.length && next < index + 40; next += 1) {
      if (next > index && lines[next].trim() === "") break;
      block.push(lines[next]);
      at ??= /^\s*--> (.+):(\d+):(\d+)$/.exec(lines[next]);
    }
    const where = at ? `${location(at[1], at[2], at[3])},` : "";
    console.log(`::error ${where}title=${property(lines[index].slice(0, 120))}::${data(block.join("\n"))}`);
    published += 1;
  } else if (panic) {
    const block = [lines[index]];
    for (let next = index + 1; next < lines.length && next < index + 16; next += 1) {
      if (lines[next].trim() === "" || lines[next].startsWith("note: ")) break;
      block.push(lines[next]);
    }
    console.log(
      `::error ${location(panic[2], panic[3], panic[4])},title=${property(`panic in ${panic[1]}`)}::${data(block.join("\n"))}`,
    );
    published += 1;
  }
}
