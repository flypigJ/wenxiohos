// AGPL-3.0-only. Adapted from lib/data/uploads/weiyun_hash.dart.
// Weiyun requires the SHA-1 state of each complete MiB in little-endian
// words, before final padding. Core File Kit supplies the final digest.
function rotateWord(word: number, shift: number): number {
  return (word << shift) | (word >>> (32 - shift))
}

export function weiyunCheckpoint(state: ArrayBuffer, chunk: ArrayBuffer, length: number): ArrayBuffer {
  if (state.byteLength !== 20 || !Number.isSafeInteger(length) || length < 0 ||
    length > chunk.byteLength || length % 64 !== 0) throw new Error('checksum')
  const current = new DataView(state)
  const view = new DataView(chunk)
  const words = new Uint32Array(80)
  for (let offset = 0; offset < length; offset += 64) {
    for (let i = 0; i < 16; i++) words[i] = view.getUint32(offset + 4 * i, false)
    for (let i = 16; i < 80; i++) {
      words[i] = rotateWord(words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16], 1)
    }
    let a = current.getUint32(0, true)
    let b = current.getUint32(4, true)
    let c = current.getUint32(8, true)
    let d = current.getUint32(12, true)
    let e = current.getUint32(16, true)
    for (let i = 0; i < 80; i++) {
      let round: number
      if (i < 20) round = ((b & c) | (~b & d)) + 0x5a827999
      else if (i < 40) round = (b ^ c ^ d) + 0x6ed9eba1
      else if (i < 60) round = ((b & c) | (b & d) | (c & d)) + 0x8f1bbcdc
      else round = (b ^ c ^ d) + 0xca62c1d6
      const next = (rotateWord(a, 5) + round + e + words[i]) >>> 0
      e = d
      d = c
      c = rotateWord(b, 30)
      b = a
      a = next
    }
    current.setUint32(0, current.getUint32(0, true) + a, true)
    current.setUint32(4, current.getUint32(4, true) + b, true)
    current.setUint32(8, current.getUint32(8, true) + c, true)
    current.setUint32(12, current.getUint32(12, true) + d, true)
    current.setUint32(16, current.getUint32(16, true) + e, true)
  }
  return state
}
