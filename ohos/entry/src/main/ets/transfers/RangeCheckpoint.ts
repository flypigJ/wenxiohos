// A slot is a whole verified block. Slot -1 represents the initial probe.
// Sorted, disjoint half-open spans keep long runs cheap in memory and on disk.
export const PROBE_SIZE = 8 * 1024
export const BLOCK_SIZE = 8 * 1024 * 1024
export const CHECKPOINT_LIMIT = 2 * 1024 * 1024
const LEGACY_PROBE_SIZE = 64 * 1024
const LEGACY_PIECES = 131072
const SMALL_PIECES = 4096
// A normal run has at most one gap per active worker. Also allow a restored
// legacy file consisting entirely of isolated blocks, plus a full worker pool.
const MAX_SPANS = LEGACY_PIECES + 8192

export class VerifiedRanges {
  private spans: number[] = []
  size: number = 0

  // Locate the first span ending after n, or the insertion point.
  private locate(n: number): number {
    let lo = 0
    let hi = this.spans.length / 2
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2)
      if (this.spans[mid * 2 + 1] <= n) lo = mid + 1
      else hi = mid
    }
    return lo * 2
  }

  nextMissing(n: number): number {
    const i = this.locate(n)
    return i < this.spans.length && this.spans[i] <= n ? this.spans[i + 1] : n
  }

  has(n: number): boolean {
    return this.nextMissing(n) !== n
  }

  add(n: number): void {
    const i = this.locate(n)
    if (i < this.spans.length && this.spans[i] <= n) return
    const left = i > 0 && this.spans[i - 1] === n
    const right = i < this.spans.length && this.spans[i] === n + 1
    if (left && right) this.spans.splice(i - 1, 2)
    else if (left) this.spans[i - 1] = n + 1
    else if (right) this.spans[i] = n
    else this.spans.splice(i, 0, n, n + 1)
    this.size++
  }

  append(first: number, end: number): void {
    this.spans.push(first, end)
    this.size += end - first
  }

  split(factor: number, count: number): VerifiedRanges {
    const result = new VerifiedRanges()
    for (let i = 0; i < this.spans.length; i += 2) {
      const start = this.spans[i]
      result.append(start === -1 ? -1 : start * factor, Math.min(count, this.spans[i + 1] * factor))
    }
    return result
  }

  pieces(): number[] {
    const result: number[] = []
    for (let i = 0; i < this.spans.length; i += 2) {
      for (let n = this.spans[i]; n < this.spans[i + 1]; n++) result.push(n)
    }
    return result
  }

  // Pairs of [missing slots since the previous end, verified slot count].
  // Encoding deltas keeps even highly fragmented checkpoints small.
  runs(): number[] {
    const result: number[] = []
    let previous = -1
    for (let i = 0; i < this.spans.length; i += 2) {
      result.push(this.spans[i] - previous, this.spans[i + 1] - this.spans[i])
      previous = this.spans[i + 1]
    }
    return result
  }

  bytes(probe: number, block: number, total: number): number {
    const count = Math.ceil((total - probe) / block)
    const last = total - probe - (count - 1) * block
    return probe + (this.size - 1) * block - (this.has(count - 1) ? block - last : 0)
  }
}

class RangeRecord {
  task: string = ''
  version: string = ''
  expected: number = 0
  probe?: number
  block: number = 0
  pieces?: number[]
  runs?: number[]
  location?: string
  check?: number
}

export class RestoredRanges {
  probe: number = PROBE_SIZE
  block: number = 0
  version: string = ''
  location: string = ''
  complete: VerifiedRanges = new VerifiedRanges()
  done: number = 0
}

function validField(text: string): boolean {
  return typeof text === 'string' && text.length > 0 && text.length <= 256 &&
    !/[\x00-\x1f\x7f]|https?:\/\/|(?:cookie|authorization)\s*:/i.test(text)
}

function validVersion(value: string): boolean {
  return validField(value) && (/^"[^"]+"$/.test(value) ||
    /^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/.test(value))
}

// Detect accidental edits to an otherwise valid offset, version or geometry.
// The remote validator remains authoritative for all subsequent responses.
function recordCheck(record: RangeRecord): number {
  const data = record.pieces ? 'p' + JSON.stringify(record.pieces) : 'r' + JSON.stringify(record.runs)
  const text = record.task + '\n' + record.version + '\n' + record.expected + '\n' +
    record.probe + '\n' + record.block + '\n' + data + (record.location ? '\n' + record.location : '')
  let a = 1
  let b = 0
  for (let i = 0; i < text.length; i++) {
    a = (a + text.charCodeAt(i)) % 65521
    b = (b + a) % 65521
  }
  return b * 65536 + a
}

export function encodeRanges(complete: VerifiedRanges, task: string, version: string, total: number,
  probe: number, block: number, bytes: number, location: string = ''): string {
  if (!validField(task) || !validVersion(version) || !complete.has(-1) ||
    complete.bytes(probe, block, total) !== bytes) return ''
  const record = new RangeRecord()
  if (location) {
    if (!/^[a-f0-9]{64}$/.test(location)) return ''
    record.location = location
  }
  record.task = task
  record.version = version
  record.expected = total
  record.probe = probe
  record.block = block
  if (complete.size <= SMALL_PIECES) record.pieces = complete.pieces()
  else {
    record.runs = complete.runs()
    if (record.runs.length > MAX_SPANS * 2) return ''
  }
  record.check = recordCheck(record)
  return JSON.stringify(record)
}

export function decodeRanges(text: string, task: string, total: number, size: number,
  streamingBlock: number): RestoredRanges | undefined {
  if (text.length > CHECKPOINT_LIMIT || !Number.isSafeInteger(total) || !Number.isSafeInteger(size) ||
    size > total || !validField(task)) return undefined
  const record = JSON.parse(text) as RangeRecord
  const probe = record.probe === undefined ? LEGACY_PROBE_SIZE : record.probe
  if ((probe !== PROBE_SIZE && probe !== LEGACY_PROBE_SIZE) || size < probe || total <= probe ||
    record.task !== task || record.expected !== total || !validVersion(record.version) ||
    (record.block !== streamingBlock && record.block !== BLOCK_SIZE)) return undefined
  const result = new RestoredRanges()
  if (record.location !== undefined) {
    if (typeof record.location !== 'string' || !/^[a-f0-9]{64}$/.test(record.location) ||
      !Number.isSafeInteger(record.check)) return undefined
    result.location = record.location
  }
  const complete = result.complete
  const limit = size === total ? Math.ceil((total - probe) / record.block) : Math.floor((size - probe) / record.block)
  if (record.pieces !== undefined) {
    if (record.runs !== undefined || !Array.isArray(record.pieces) || !record.pieces.length ||
      record.pieces.length > LEGACY_PIECES) return undefined
    for (const n of record.pieces) {
      if (!Number.isSafeInteger(n) || n < -1 || n >= limit) return undefined
    }
    if (record.check !== undefined && record.check !== recordCheck(record)) return undefined
    // An older writer recorded completion order, which can be arbitrary.
    record.pieces.sort((a: number, b: number) => a - b)
    for (const n of record.pieces) complete.add(n)
    if (!complete.has(-1) || complete.size !== record.pieces.length) return undefined
  } else {
    const runs = record.runs
    if (!Array.isArray(runs) || !runs.length || runs.length % 2 || runs.length > MAX_SPANS * 2 ||
      runs[0] !== 0 || !Number.isSafeInteger(record.check)) return undefined
    let previous = -1
    for (let i = 0; i < runs.length; i += 2) {
      const gap = runs[i]
      const length = runs[i + 1]
      if (!Number.isSafeInteger(gap) || gap < (i === 0 ? 0 : 1) || !Number.isSafeInteger(length) || length <= 0) {
        return undefined
      }
      const start = previous + gap
      const end = start + length
      if (end > limit) return undefined
      complete.append(start, end)
      previous = end
    }
    if (record.check !== recordCheck(record)) return undefined
  }
  result.probe = probe
  result.block = record.block
  result.version = record.version
  result.done = complete.bytes(probe, record.block, total)
  return result
}
