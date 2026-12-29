// Only the visible Web rectangle enters Scan Kit. Do not persist the page or the decoded payload.
export interface Bounds {
  left: number
  top: number
  right: number
  bottom: number
}

export interface CodePixels {
  side: number
  rgba: ArrayBuffer
}

export function grayFrame(pixels: ArrayBuffer, width: number, height: number): ArrayBuffer {
  const count = width * height
  if (width < 2 || height < 2 || width % 2 || height % 2 || count > 12000000 || pixels.byteLength !== count * 4) {
    throw new Error('网页尺寸异常')
  }
  const src = new Uint8Array(pixels)
  const frame = new ArrayBuffer(count + count / 2)
  const dst = new Uint8Array(frame)
  dst.fill(128, count)
  // Symmetric red/blue weights handle both BGRA and RGBA snapshots.
  for (let i = 0; i < count; i++) {
    const offset = i * 4
    dst[i] = (src[offset] + 2 * src[offset + 1] + src[offset + 2]) >> 2
  }
  return frame
}

export function cropCode(gray: ArrayBuffer, width: number, height: number, box: Bounds): CodePixels | undefined {
  const left = Math.floor(box.left)
  const top = Math.floor(box.top)
  const w = Math.ceil(box.right) - left
  const h = Math.ceil(box.bottom) - top
  const span = Math.max(w, h)
  if (!Number.isFinite(left + top + span) || left < 0 || top < 0 || left + w > width || top + h > height ||
    Math.min(w, h) < 32 || span > 2048 || Math.min(w, h) < span * 0.85 || gray.byteLength < width * height) return undefined

  // Keep the original modules, add a white quiet zone without copying surrounding form text.
  const side = span + 2 * Math.ceil(span / 5) + span % 2
  const rgba = new ArrayBuffer(side * side * 4)
  const result = new Uint8Array(rgba)
  result.fill(255)
  const source = new Uint8Array(gray)
  const start = Math.floor((side - h) / 2) * side + Math.floor((side - w) / 2)
  for (let row = 0; row < h; row++) {
    for (let col = 0; col < w; col++) {
      const offset = (start + side * row + col) * 4
      const value = source[(top + row) * width + left + col]
      result[offset] = value
      result[offset + 1] = value
      result[offset + 2] = value
    }
  }
  return { side, rgba }
}
