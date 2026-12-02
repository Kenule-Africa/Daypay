// QR helpers for tests: rebuild the module grid from the rendered SVG path
// and decode it with an independent reader (jsQR), so a test proves what a
// phone camera would read.
import jsQR from "jsqr";

/** Rebuilds the module grid from the SVG path, as a renderer would draw it. */
export function modulesFromPath(path, size) {
  const grid = Array.from({ length: size }, () => Array(size).fill(false));
  for (const [, x, y, width] of path.matchAll(/M(\d+) (\d+)h(\d+)v1h-\3z/g)) {
    for (let dx = 0; dx < Number(width); dx++) grid[Number(y)][Number(x) + dx] = true;
  }
  return grid;
}

/** Decodes a module grid with an independent QR reader. */
export function decode(grid, scale = 4) {
  const width = grid.length * scale;
  const pixels = new Uint8ClampedArray(width * width * 4);
  for (let y = 0; y < width; y++) {
    for (let x = 0; x < width; x++) {
      const value = grid[Math.floor(y / scale)][Math.floor(x / scale)] ? 0 : 255;
      pixels.set([value, value, value, 255], (y * width + x) * 4);
    }
  }
  return jsQR(pixels, width, width)?.data ?? null;
}
