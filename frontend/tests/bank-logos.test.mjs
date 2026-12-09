import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { test } from "node:test";
import { BANK_LOGOS, bankLogoSrc, DEFAULT_BANK_LOGO, institutionCode, logoCoverage } from "../lib/bank-logos.ts";
import { accountLookupKey } from "../lib/payments.ts";

const PUBLIC = new URL("../public/", import.meta.url);

test("institution codes are kept exactly as the provider sends them", () => {
  assert.equal(institutionCode("058"), "058");
  assert.equal(institutionCode("000013"), "000013");
  assert.equal(institutionCode("090267"), "090267");
  assert.equal(institutionCode("50211"), "50211");
  for (const bad of [58, null, undefined, "", "../058", "058.svg", "05 8", "a".repeat(21)]) {
    assert.equal(institutionCode(bad), null, String(bad));
  }
});

test("a code without an approved logo, or an unsafe one, resolves to the default icon", () => {
  assert.equal(DEFAULT_BANK_LOGO, "/banks/default.svg");
  for (const code of ["058", "58", "999999", "090267"]) {
    const src = bankLogoSrc("ng", code);
    const asset = BANK_LOGOS.ng[code];
    assert.equal(src, asset ? `/banks/ng/${code}.${asset.ext}` : DEFAULT_BANK_LOGO, code);
  }
  assert.equal(bankLogoSrc("ng", "../../logo1"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "__proto__"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("gh", "058"), DEFAULT_BANK_LOGO, "another country never borrows Nigeria's logos");
  assert.equal(bankLogoSrc("../ng", "058"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("NG", null), DEFAULT_BANK_LOGO);
});

test("a leading zero is never dropped when matching a logo", () => {
  // "058" and "58" are different institutions to the provider.
  const fake = { ng: { "058": { ext: "svg" } } };
  const lookup = (code) => (Object.prototype.hasOwnProperty.call(fake.ng, code) ? `/banks/ng/${code}.svg` : DEFAULT_BANK_LOGO);
  assert.equal(lookup("058"), "/banks/ng/058.svg");
  assert.equal(lookup("58"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "58"), DEFAULT_BANK_LOGO);
});

test("coverage reports name every institution still showing the default icon", () => {
  const codes = ["058", "011", "090267"];
  const { covered, missing } = logoCoverage("ng", codes);
  assert.equal(covered + missing.length, codes.length);
  for (const code of missing) assert.equal(bankLogoSrc("ng", code), DEFAULT_BANK_LOGO);
});

test("every manifest entry has its file, a source and usage terms; no file is unlisted", () => {
  for (const [country, entries] of Object.entries(BANK_LOGOS)) {
    assert.match(country, /^[a-z]{2}$/);
    const dir = new URL(`banks/${country}/`, PUBLIC);
    const files = existsSync(dir) ? readdirSync(dir).filter(name => !name.startsWith(".")) : [];
    for (const [code, asset] of Object.entries(entries)) {
      assert.ok(institutionCode(code), code);
      assert.ok(asset.source && asset.terms, `${country}/${code} records its source and terms`);
      assert.ok(files.includes(`${code}.${asset.ext}`), `${country}/${code}.${asset.ext} exists`);
    }
    for (const file of files) {
      const [code, ext] = file.split(".");
      assert.equal(entries[code]?.ext, ext, `${country}/${file} is recorded in the manifest`);
    }
  }
});

/** Anything that can run or fetch: scripts, handlers, external references, embedded documents. */
function unsafeSvg(text) {
  return /<script|<foreignObject|<iframe|<embed|<object|\son[a-z]+\s*=|javascript:|(?:xlink:)?href\s*=\s*["'](?!#)|url\(\s*["']?(?!#)|<!ENTITY|@import/i.test(text);
}

test("bank SVGs are sanitised: no scripts, handlers or external references", () => {
  assert.ok(unsafeSvg('<svg><script>alert(1)</script></svg>'));
  assert.ok(unsafeSvg('<svg onload="x()"></svg>'));
  assert.ok(unsafeSvg('<svg><image href="https://example.com/x.png"/></svg>'));
  assert.ok(!unsafeSvg('<svg><use href="#a"/></svg>'));
  const walk = dir => readdirSync(dir, { withFileTypes: true }).flatMap(entry =>
    entry.isDirectory() ? walk(new URL(`${entry.name}/`, dir)) : [new URL(entry.name, dir)]);
  const svgs = walk(new URL("banks/", PUBLIC)).filter(file => file.pathname.endsWith(".svg"));
  assert.ok(svgs.some(file => file.pathname.endsWith("/banks/default.svg")));
  for (const file of svgs) assert.ok(!unsafeSvg(readFileSync(file, "utf8")), file.pathname);
});

test("a lookup is identified by bank and full number, so earlier answers can't be shown", () => {
  assert.equal(accountLookupKey("058", "0123456789"), "058:0123456789");
  assert.equal(accountLookupKey("090267", " 0123456789 "), "090267:0123456789");
  assert.notEqual(accountLookupKey("058", "0123456789"), accountLookupKey("058", "0123456788"));
  assert.notEqual(accountLookupKey("058", "0123456789"), accountLookupKey("58", "0123456789"));
  for (const [bank, number] of [["", "0123456789"], ["058", "012345678"], ["058", "01234567890"], ["05:8", "0123456789"]]) {
    assert.equal(accountLookupKey(bank, number), null, `${bank} ${number}`);
  }
});

function pngSize(url) {
  const bytes = readFileSync(url);
  assert.equal(bytes.toString("hex", 0, 8), "89504e470d0a1a0a");
  return { width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) };
}

test("the official logo files are present and the web derivatives keep their proportions", async () => {
  const { BRAND } = await import("../components/brand/logo-assets.ts");
  const sources = { mark: pngSize(new URL("logo1.png", PUBLIC)), full: pngSize(new URL("logo2.png", PUBLIC)) };
  assert.deepEqual(sources.mark, { width: 1774, height: 887 }, "logo1.png is the supplied file");
  assert.deepEqual(sources.full, { width: 2170, height: 725 }, "logo2.png is the supplied file");
  // The derivatives trim transparent padding only: their ratio is the artwork's (916×706 and 2140×341 px).
  for (const [name, artwork] of [["mark", 916 / 706], ["full", 2140 / 341]]) {
    const asset = BRAND[name];
    const size = pngSize(new URL(asset.src.slice(1), PUBLIC));
    assert.deepEqual(size, { width: asset.width, height: asset.height }, name);
    assert.ok(Math.abs(size.width / size.height - artwork) < 0.01, `${name} keeps its proportions`);
  }
});
