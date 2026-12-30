import { fileIo as fs } from '@kit.CoreFileKit'
import { DownloadPlayback } from '../media/MediaFormat'
import { VerifiedRanges } from './RangeCheckpoint'

interface Demand {
  first: number
  last: number
  current: () => boolean
}

// A sparse file's length says nothing about which bytes have arrived. Only the
// range job can grant reads, and only after validating and writing a whole slot.
export class PlaybackWindow implements DownloadPlayback {
  readonly bytes: number
  readonly valid: () => boolean
  private readonly path: string
  private readonly complete: VerifiedRanges
  private readonly block: number
  private readonly probe: number
  private readonly published: () => boolean
  private waiting: Demand[] = []

  constructor(path: string, bytes: number, complete: VerifiedRanges, block: number, probe: number,
    valid: () => boolean, published: () => boolean) {
    this.path = path
    this.bytes = bytes
    this.complete = complete
    this.block = block
    this.probe = probe
    this.valid = valid
    this.published = published
  }

  // The next free worker can serve a seek (including an MP4 tail index).
  // Slots below the cursor have already been assigned to ordinary downloads.
  priority(cursor: number, reserved: Set<number>): number | undefined {
    if (!this.waiting.length || !this.valid()) return undefined
    for (const request of this.waiting) {
      if (!request.current()) continue
      let index = this.complete.nextMissing(Math.max(cursor, request.first))
      while (index <= request.last && reserved.has(index)) index = this.complete.nextMissing(index + 1)
      if (index <= request.last) return index
    }
    return undefined
  }

  // A route downgrade can leave already assigned slots waiting for admission.
  // Prefer these precise offsets inside this task's share of the pool.
  needed(): number[] {
    const positions: number[] = []
    if (!this.waiting.length || !this.valid()) return positions
    for (const demand of this.waiting) {
      if (demand.current() && !this.complete.has(demand.first)) positions.push(this.probe + demand.first * this.block)
    }
    return positions
  }

  private check(current: () => boolean): void {
    if (!current()) throw new Error('cancelled')
    if (!this.valid()) throw new Error('changed')
  }

  private async open(): Promise<fs.File> {
    if (this.published()) return fs.open(this.path, fs.OpenMode.READ_ONLY)
    try {
      return await fs.open(this.path + '.part', fs.OpenMode.READ_ONLY)
    } catch {
      // The queue may have atomically renamed the file during open().
      if (!this.published() || !this.valid()) throw new Error('changed')
      return fs.open(this.path, fs.OpenMode.READ_ONLY)
    }
  }

  async read(offset: number, length: number, current: () => boolean): Promise<ArrayBuffer> {
    this.check(current)
    if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(length) || offset < 0 ||
      offset >= this.bytes || length <= 0) throw new Error('invalid')
    const end = offset + Math.min(length, this.bytes - offset, 1024 * 1024)
    const first = offset < this.probe ? -1 : Math.floor((offset - this.probe) / this.block)
    if (!this.complete.has(first)) {
      if (this.waiting.filter((entry: Demand) => entry.current()).length >= 4) throw new Error('buffering')
      const demand: Demand = { first, last: Math.floor((end - 1 - this.probe) / this.block), current }
      this.waiting.push(demand)
      try {
        const deadline = Date.now() + 20000
        while (!this.complete.has(first)) {
          if (Date.now() >= deadline) throw new Error('buffering')
          await new Promise<void>((resolve) => setTimeout(resolve, 60))
          this.check(current)
        }
      } finally {
        this.waiting.splice(this.waiting.indexOf(demand), 1)
      }
    }
    const limit = this.probe + this.complete.nextMissing(first) * this.block
    const count = Math.min(end, limit) - offset
    const buffer = new ArrayBuffer(count)
    const file = await this.open()
    try {
      this.check(current)
      if (await fs.read(file.fd, buffer, { offset, length: count }) !== count) throw new Error('changed')
    } finally {
      await fs.close(file.fd)
    }
    this.check(current)
    return buffer
  }
}
