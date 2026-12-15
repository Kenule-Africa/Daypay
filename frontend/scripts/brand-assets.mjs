// Builds the web derivatives of the official DeyPay logo files without
// altering them: public/logo1.png (the mark) and public/logo2.png (the full
// logo) stay byte-for-byte as supplied. The derivatives only trim transparent
// padding and scale down with area averaging; colours, proportions and
// artwork are unchanged. Run after replacing a source file:
//
//   node scripts/brand-assets.mjs
//
// Uses only Node's zlib, so it adds no dependency to the app or image.
import { readFileSync, writeFileSync } from "node:fs";
import { deflateSync, inflateSync } from "node:zlib";

const CRC_TABLE = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
function crc32(bytes) {
  let c = 0xffffffff;
  for (const b of bytes) c = CRC_TABLE[(c ^ b) & 255] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

/** 8-bit RGB or RGBA, non-interlaced PNG → { w, h, px } (always RGBA). */
export function decodePng(file) {
  const b = readFileSync(file);
  let p = 8;
  let w, h, depth, type, interlace;
  const idat = [];
  while (p < b.length) {
    const len = b.readUInt32BE(p);
    const t = b.toString("ascii", p + 4, p + 8);
    const d = b.subarray(p + 8, p + 8 + len);
    if (t === "IHDR") [w, h, depth, type, interlace] = [d.readUInt32BE(0), d.readUInt32BE(4), d[8], d[9], d[12]];
    if (t === "IDAT") idat.push(d);
    p += 12 + len;
  }
  if (depth !== 8 || (type !== 6 && type !== 2) || interlace !== 0) throw new Error(`${file}: expected 8-bit RGB or RGBA, non-interlaced`);
  const raw = inflateSync(Buffer.concat(idat));
  const bpp = type === 6 ? 4 : 3;
  const stride = w * bpp;
  const px = Buffer.alloc(h * stride);
  for (let y = 0; y < h; y++) {
    const filter = raw[y * (stride + 1)];
    for (let x = 0; x < stride; x++) {
      const a = x >= bpp ? px[y * stride + x - bpp] : 0;
      const up = y ? px[(y - 1) * stride + x] : 0;
      const c = y && x >= bpp ? px[(y - 1) * stride + x - bpp] : 0;
      let v = raw[y * (stride + 1) + 1 + x];
      if (filter === 1) v += a;
      else if (filter === 2) v += up;
      else if (filter === 3) v += (a + up) >> 1;
      else if (filter === 4) {
        const pp = a + up - c;
        const [pa, pb, pc] = [Math.abs(pp - a), Math.abs(pp - up), Math.abs(pp - c)];
        v += pa <= pb && pa <= pc ? a : pb <= pc ? up : c;
      }
      px[y * stride + x] = v & 255;
    }
  }
  if (bpp === 4) return { w, h, px };
  const rgba = Buffer.alloc(w * h * 4, 255);
  for (let i = 0; i < w * h; i++) px.copy(rgba, i * 4, i * 3, i * 3 + 3);
  return { w, h, px: rgba };
}

export function encodePng({ w, h, px }) {
  const rows = Buffer.alloc(h * (w * 4 + 1));
  for (let y = 0; y < h; y++) px.copy(rows, y * (w * 4 + 1) + 1, y * w * 4, (y + 1) * w * 4);
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type, "ascii"), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(crc32(body), body.length + 4);
    return out;
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0);
  ihdr.writeUInt32BE(h, 4);
  ihdr.set([8, 6, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk("IHDR", ihdr),
    chunk("IDAT", deflateSync(rows, { level: 9 })),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

/** The smallest box holding every pixel more than barely visible. */
export function contentBox({ w, h, px }, threshold = 8) {
  let [x0, y0, x1, y1] = [w, h, -1, -1];
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      if (px[(y * w + x) * 4 + 3] > threshold) {
        x0 = Math.min(x0, x);
        y0 = Math.min(y0, y);
        x1 = Math.max(x1, x);
        y1 = Math.max(y1, y);
      }
    }
  }
  if (x1 < 0) throw new Error("empty image");
  return { x: x0, y: y0, w: x1 - x0 + 1, h: y1 - y0 + 1 };
}

/** Crops `box` (with `pad` transparent pixels kept around it) and area-averages it to `outW`×`outH`. */
export function cropResize(image, box, outW, outH) {
  const out = Buffer.alloc(outW * outH * 4);
  const sx = box.w / outW;
  const sy = box.h / outH;
  for (let oy = 0; oy < outH; oy++) {
    const fy0 = box.y + oy * sy;
    const fy1 = fy0 + sy;
    for (let ox = 0; ox < outW; ox++) {
      const fx0 = box.x + ox * sx;
      const fx1 = fx0 + sx;
      let [r, g, b, a, area] = [0, 0, 0, 0, 0];
      for (let y = Math.floor(fy0); y < Math.ceil(fy1); y++) {
        const wy = Math.min(fy1, y + 1) - Math.max(fy0, y);
        for (let x = Math.floor(fx0); x < Math.ceil(fx1); x++) {
          const wx = Math.min(fx1, x + 1) - Math.max(fx0, x);
          const weight = wx * wy;
          const inside = x >= 0 && y >= 0 && x < image.w && y < image.h;
          const i = (y * image.w + x) * 4;
          const alpha = inside ? image.px[i + 3] : 0;
          // Premultiplied, so transparent pixels never tint the edges.
          r += (inside ? image.px[i] : 0) * alpha * weight;
          g += (inside ? image.px[i + 1] : 0) * alpha * weight;
          b += (inside ? image.px[i + 2] : 0) * alpha * weight;
          a += alpha * weight;
          area += weight;
        }
      }
      const o = (oy * outW + ox) * 4;
      if (a > 0) {
        out[o] = Math.round(r / a);
        out[o + 1] = Math.round(g / a);
        out[o + 2] = Math.round(b / a);
      }
      out[o + 3] = Math.round(a / area);
    }
  }
  return { w: outW, h: outH, px: out };
}

function fit(box, height) {
  return { w: Math.round((box.w * height) / box.h), h: height };
}

if (import.meta.url === `file://${process.argv[1].replace(/\\/g, "/").replace(/^([A-Za-z]):/, "/$1:")}` || process.argv[1]?.endsWith("brand-assets.mjs")) {
  const mark = decodePng("public/logo1.png");
  const full = decodePng("public/logo2.png");
  const markBox = contentBox(mark);
  const fullBox = contentBox(full);

  // Rendered at most 40 px (mark) and 36 px (full logo) tall; 4× covers high-density screens.
  const markSize = fit(markBox, 160);
  const fullSize = fit(fullBox, 144);
  writeFileSync("public/brand/deypay-mark.png", encodePng(cropResize(mark, markBox, markSize.w, markSize.h)));
  writeFileSync("public/brand/deypay-logo.png", encodePng(cropResize(full, fullBox, fullSize.w, fullSize.h)));

  // App icon, favicon and link previews come from the owner's square app icon,
  // public/brand/deypay-app-icon.png (white mark on brand purple, kept as
  // supplied). Icons are straight downscales; the preview centres it on
  // a 1200×630 canvas.
  const appIcon = decodePng("public/brand/deypay-app-icon.png");
  const whole = { x: 0, y: 0, w: appIcon.w, h: appIcon.h };
  const square = size => encodePng(cropResize(appIcon, whole, size, size));
  writeFileSync("app/icon.png", square(96));
  writeFileSync("app/apple-icon.png", square(180));
  writeFileSync("public/icons/icon-192.png", square(192));
  writeFileSync("public/icons/icon-512.png", square(512));
  // The mark sits inside the central 80 % safe zone, so the same art is maskable.
  writeFileSync("public/icons/maskable-512.png", square(512));
  // The whole icon, 630 px square, centred; the side margins repeat each
  // row's edge pixel so the background continues with no seam.
  const tile = cropResize(appIcon, whole, 630, 630);
  const wide = { w: 1200, h: 630, px: Buffer.alloc(1200 * 630 * 4) };
  const left = (1200 - 630) / 2;
  for (let y = 0; y < 630; y++) {
    for (let x = 0; x < 1200; x++) {
      const sx = Math.min(629, Math.max(0, x - left));
      tile.px.copy(wide.px, (y * 1200 + x) * 4, (y * 630 + sx) * 4, (y * 630 + sx) * 4 + 4);
    }
  }
  const preview = encodePng(wide);
  writeFileSync("app/opengraph-image.png", preview);
  writeFileSync("app/twitter-image.png", preview);
  console.log({ mark: markSize, full: fullSize, markBox, fullBox });
}
