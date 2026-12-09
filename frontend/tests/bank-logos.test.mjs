import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { test } from "node:test";
import { BANK_LOGOS, bankLogoSrc, DEFAULT_BANK_LOGO, institutionCode, institutionIdentity, logoCoverage } from "../lib/bank-logos.ts";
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

// OnSwitch's actual production directory (2026-12-09), the same snapshot the
// backend tests use. A test reference only: at run time the directory always
// comes from the provider through GET /api/v1/banks.
const DIRECTORY = JSON.parse(readFileSync(new URL("../../backend/tests/fixtures/onswitch/institutions-ng-2026-12-09.json", import.meta.url), "utf8")).data;
const namesOf = code => DIRECTORY.filter(item => item.code === code).map(item => item.name);

test("a code without an approved logo, or an unsafe one, resolves to the default icon", () => {
  assert.equal(DEFAULT_BANK_LOGO, "/banks/default.svg");
  for (const item of DIRECTORY) {
    const asset = BANK_LOGOS.ng[item.code];
    const expected = asset && namesOf(item.code).length === 1 ? `/banks/ng/${item.code}.${asset.ext}` : DEFAULT_BANK_LOGO;
    assert.equal(bankLogoSrc("ng", item.code, item.name), expected, item.code);
  }
  assert.equal(bankLogoSrc("ng", "../../logo1", "First Bank"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "__proto__", "First Bank"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("gh", "000016", "First Bank"), DEFAULT_BANK_LOGO, "another country never borrows Nigeria's logos");
  assert.equal(bankLogoSrc("../ng", "000016", "First Bank"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("NG", null, "First Bank"), DEFAULT_BANK_LOGO);
});

test("a logo needs both its exact code and the institution the provider names for it", () => {
  assert.equal(bankLogoSrc("ng", "000016", "First Bank"), "/banks/ng/000016.png");
  assert.equal(bankLogoSrc("NG", "000016", "  FIRST   bank "), "/banks/ng/000016.png", "case and spacing aside");
  // A reused or reassigned code shows the default icon, never another bank's logo.
  assert.equal(bankLogoSrc("ng", "000016", "Orokam Microfinance Bank"), DEFAULT_BANK_LOGO);
  // No fuzzy matching: a similar name is a different identity.
  assert.equal(bankLogoSrc("ng", "000016", "First Bank of Nigeria"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "000016", "FirstBank"), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "000016", ""), DEFAULT_BANK_LOGO);
  assert.equal(bankLogoSrc("ng", "000016", undefined), DEFAULT_BANK_LOGO);
  // A name never finds a logo under another code.
  assert.equal(bankLogoSrc("ng", "16", "First Bank"), DEFAULT_BANK_LOGO);
  assert.equal(institutionIdentity(" Kuda Microfinance  Bank "), "kuda microfinance bank");
});

test("the actual directory: variable-length codes, leading zeros and no country per entry", () => {
  assert.equal(DIRECTORY.length, 367);
  assert.ok(DIRECTORY.every(item => Object.keys(item).sort().join() === "code,name"));
  const codes = new Set(DIRECTORY.map(item => item.code));
  assert.equal(codes.size, 364);
  const lengths = new Set(DIRECTORY.map(item => item.code.length));
  assert.deepEqual([...lengths].sort(), [3, 5, 6]);
  for (const item of DIRECTORY) assert.equal(institutionCode(item.code), item.code, "kept exactly as issued");
  assert.deepEqual(namesOf("000013"), ["Guaranty Trust Bank"]);
  assert.deepEqual(namesOf("058"), [], "the documentation's GTBank example is not the provider's code");
});

test("codes the provider gives to several institutions never show a logo", () => {
  const conflicts = [...new Set(DIRECTORY.map(item => item.code))].filter(code => namesOf(code).length > 1).sort();
  assert.deepEqual(conflicts, ["090567", "100010"]);
  assert.deepEqual(namesOf("090567"), ["OK Microfinance Bank", "Flutterwave Microfinance Bank", "Orokam Microfinance Bank"]);
  assert.deepEqual(namesOf("100010"), ["Teasy International", "Teasy Mobile"]);
  for (const code of conflicts) {
    assert.ok(!Object.prototype.hasOwnProperty.call(BANK_LOGOS.ng, code), `${code} has no logo while it is ambiguous`);
    for (const name of namesOf(code)) assert.equal(bankLogoSrc("ng", code, name), DEFAULT_BANK_LOGO);
  }
});

test("every logo is recorded against the institution the provider names for its code", () => {
  for (const [code, asset] of Object.entries(BANK_LOGOS.ng)) {
    assert.deepEqual(namesOf(code), [asset.institution], `${code} is ${asset.institution} in the provider's directory`);
  }
});

test("coverage is reported against the actual directory", () => {
  const { covered, missing } = logoCoverage("ng", DIRECTORY);
  assert.equal(covered, Object.keys(BANK_LOGOS.ng).length);
  assert.equal(covered + missing.length, DIRECTORY.length);
  for (const item of missing) assert.equal(bankLogoSrc("ng", item.code, item.name), DEFAULT_BANK_LOGO);
  console.log(`bank logo coverage: ${covered} of ${DIRECTORY.length} directory entries (${new Set(DIRECTORY.map(i => i.code)).size} codes)`);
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
