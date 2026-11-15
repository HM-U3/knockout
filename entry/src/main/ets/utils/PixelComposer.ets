/** Pixel-only helpers shared by previews and exports; no Canvas readback or density assumptions. */
export class PixelComposer {
  /** Normalize decoded premultiplied RGB once. All downstream buffers use straight RGBA. */
  static straightRGBA(rgba: Uint8Array, premultiplied: boolean): Uint8Array {
    const result = new Uint8Array(rgba);
    if (!premultiplied) {
      return result;
    }
    for (let i = 0; i < result.length; i += 4) {
      const alpha = result[i + 3];
      if (alpha > 0 && alpha < 255) {
        result[i] = Math.min(255, Math.round(result[i] * 255 / alpha));
        result[i + 1] = Math.min(255, Math.round(result[i + 1] * 255 / alpha));
        result[i + 2] = Math.min(255, Math.round(result[i + 2] * 255 / alpha));
      }
    }
    return result;
  }

  /**
   * The sample center remains under the crosshair, even at image edges.
   * Out-of-bounds pixels use checkerboard instead of shifting/cropping the window.
   */
  static loupe(rgba: Uint8Array, alpha: Uint8Array, width: number, height: number,
    centerX: number, centerY: number, span: number, side: number): ArrayBuffer {
    const buffer = new ArrayBuffer(side * side * 4);
    const out = new Uint8Array(buffer);
    for (let y = 0; y < side; y++) {
      const sy = Math.floor(centerY + (y + 0.5 - side / 2) * span / side);
      for (let x = 0; x < side; x++) {
        const sx = Math.floor(centerX + (x + 0.5 - side / 2) * span / side);
        const light = (Math.floor(x / 10) + Math.floor(y / 10)) % 2 === 0;
        const cr = light ? 0x2E : 0x25;
        const cg = light ? 0x3B : 0x31;
        const cb = light ? 0x35 : 0x2C;
        const target = (y * side + x) * 4;
        if (sx >= 0 && sy >= 0 && sx < width && sy < height) {
          const index = sy * width + sx;
          const source = index * 4;
          const opacity = alpha[index] / 255;
          out[target] = Math.round(rgba[source] * opacity + cr * (1 - opacity));
          out[target + 1] = Math.round(rgba[source + 1] * opacity + cg * (1 - opacity));
          out[target + 2] = Math.round(rgba[source + 2] * opacity + cb * (1 - opacity));
        } else {
          out[target] = cr;
          out[target + 1] = cg;
          out[target + 2] = cb;
        }
        out[target + 3] = 255;
      }
    }
    return buffer;
  }
}
