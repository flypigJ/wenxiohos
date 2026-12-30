// AGPL-3.0-only. Keep the read-only picker descriptor open throughout both
// passes. A local retry can bind a digest to a job, never a picker grant.
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { extension, mimeOf } from '../../media/MediaFormat'
import { gcidPartBytes, pikpakBlockSize } from '../Files'
import { PartSource } from './UploadParts'

export interface UploadProgress {
  name: string
  phase: string
  done: number
  total: number
}

// Only created from the refreshed personal-drive listing for a selected
// source. Never accept a digest pasted by a user or stored in a favorite.
export interface RapidFile {
  name: string
  size: number
  md5: string
}

export interface FileHashes {
  md5: string
  sha1: string
  slice: string
  blocks: string[]
}

export const BAIDU_BLOCK = 4 * 1024 * 1024
const READ_SIZE = 512 * 1024
export const MAX_PART = 16 * 1024 * 1024
export const MAX_COPY_SELECTION = 3000
// Core File Kit declares LocationType outside the fileIo namespace. Its
// LOCAL bit is also set when a synced file is present on both ends.
const LOCATION_LOCAL = 1 << 0

export function checkLocal(stat: fs.Stat): void {
  if (!stat.isFile() || (stat.location & LOCATION_LOCAL) === 0) throw new Error('local')
  if (!Number.isSafeInteger(stat.size) || stat.size <= 0) throw new Error('empty')
  if (stat.size > MAX_PART * 10000) throw new Error('large')
}

export function sameStat(initial: fs.Stat, stat: fs.Stat): boolean {
  return stat.size === initial.size && stat.ino === initial.ino && stat.mtime === initial.mtime &&
    stat.mtimeNs === initial.mtimeNs && stat.ctimeNs === initial.ctimeNs
}

export function validName(name: string): boolean {
  return !!name && name.length <= 255 && name.trim() === name && name !== '.' && name !== '..' &&
    !/[\\/:*?"<>|\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/.test(name) &&
    !/%(?:2f|5c|2e|00)/i.test(name)
}

export function driveUpload(platform: string): boolean {
  return ['xunlei', 'pikpak', 'guangya', 'wopan', 'ilanzou', 'feijipan', 'tianyi', 'weiyun'].includes(platform)
}

export function copyByteLimit(platform: string, api: number): number {
  if ((platform === 'lanzou' || platform === 'pan115') && api < 26) return MAX_PART
  if (platform === 'baidu') return BAIDU_BLOCK * 10000
  if (['aliyun', 'xunlei', 'pikpak', 'guangya', 'feijipan'].includes(platform)) return MAX_PART * 9000
  if (platform === 'ilanzou') return 8 * 1024 * 1024 * 10000
  if (platform === 'tianyi') return 10 * 1024 * 1024 * 10000
  if (platform === 'pan115') return 5 * 1024 * 1024 * 1024
  return MAX_PART * 10000
}

export function uploadSupported(platform: string): boolean {
  return driveUpload(platform) || ['quark', 'uc', 'baidu', 'aliyun', 'pan123', 'ctfile', 'lanzou', 'c139', 'pan115'].includes(platform)
}

export function validParent(platform: string, parent: string): boolean {
  if (!uploadSupported(platform)) return false
  if (platform === 'ilanzou' || platform === 'feijipan') return parent === '0' || /^d:[1-9]\d{0,31}$/.test(parent)
  if (platform === 'tianyi') return /^(?:0|[1-9]\d{0,31})$/.test(parent)
  if (platform === 'wopan') return /^[a-zA-Z0-9_-]{1,128}$/.test(parent)
  if (driveUpload(platform)) return /^[a-zA-Z0-9_-]{1,256}$/.test(parent) &&
    !['root', 'undefined', 'null'].includes(parent)
  if (platform === 'pan115') return /^(0|[1-9]\d{0,31})$/.test(parent)
  if (platform === 'c139') return /^[a-zA-Z0-9_-]{1,256}$/.test(parent) && parent !== 'root'
  if (platform === 'ctfile') return parent === '0' || /^d[1-9]\d{0,31}$/.test(parent)
  if (platform === 'lanzou') return parent === '0' || /^d:[1-9]\d{0,23}$/.test(parent)
  if (platform === 'aliyun') return parent === '0' || /^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,160}$/.test(parent)
  if (platform === 'pan123') return /^(0|[1-9]\d{0,15})$/.test(parent) && Number.isSafeInteger(Number(parent))
  if (parent === '0') return true
  if (platform !== 'baidu') return /^[a-zA-Z0-9_-]{1,128}$/.test(parent)
  return parent === '/' || (parent.startsWith('/') && parent.length <= 8192 &&
    parent.slice(1).split('/').every((part: string) => validName(part)))
}

// MD5 and SHA-1 are required upload protocol fields, not security decisions.
export function wireMd5(data: ArrayBuffer): string {
  const digest = hash.createHash('md5')
  digest.update(data)
  return digest.digest().toLowerCase()
}

export class UploadFile implements PartSource {
  readonly name: string
  readonly size: number
  readonly modified: number
  readonly mime: string
  private file: fs.File
  private initial: fs.Stat
  private guard: () => void
  private progress: (value: UploadProgress) => void
  private lastUpdate: number = 0
  private lastPhase: string = ''
  private lastDone: number = -1
  private original: string = ''
  private observeRead?: (offset: number, bytes: ArrayBuffer) => Promise<void>
  private observeSha?: (digest: string) => void

  get originalMd5(): string { return this.original }

  constructor(file: fs.File, initial: fs.Stat, guard: () => void, progress: (value: UploadProgress) => void,
    sourceName?: string) {
    // For a relay the temporary file has an unrelated, private cache name.
    const name = sourceName ?? file.name
    if (!validName(name)) throw new Error('name')
    checkLocal(initial)
    this.file = file
    this.initial = initial
    this.size = initial.size
    this.modified = Math.floor(initial.mtime * 1000)
    this.name = name
    const mime = mimeOf(extension(name, ''))
    this.mime = typeof mime === 'string' && mime.includes('/') ? mime : 'application/octet-stream'
    this.guard = guard
    this.progress = progress
  }

  private report(phase: string, done: number): void {
    const now = Date.now()
    if (phase === this.lastPhase && (done <= this.lastDone || (done !== this.size && now - this.lastUpdate < 150))) return
    this.lastUpdate = now
    this.lastPhase = phase
    this.lastDone = done
    this.progress({ phase, done, total: this.size, name: this.name })
  }

  checking(done: number = 0): void {
    this.report('检查文件', done)
    this.guard()
  }

  uploading(done: number): void {
    this.report('正在上传', done)
  }

  confirming(): void {
    this.report('正在确认', this.size)
    this.guard()
  }

  async unchanged(): Promise<void> {
    this.guard()
    const stat = await fs.stat(this.file.fd)
    this.guard()
    if (!stat.isFile() || !sameStat(this.initial, stat)) throw new Error('changed')
  }

  // These providers already read the complete original, in order, before
  // their first mutation. Feed the recovery hash from that same pass. Never
  // count retries, overlapping reads or a partial scan as a full digest.
  async verifyLocal(platform: string, checked: (digest: string) => void): Promise<void> {
    if (platform === 'c139') {
      this.observeSha = checked
      return
    }
    if (!['quark', 'uc', 'baidu', 'pan123', 'xunlei', 'pikpak', 'guangya', 'tianyi', 'weiyun',
      'feijipan', 'ilanzou'].includes(platform)) {
      checked(await this.sha256())
      return
    }
    const checksum = hash.createHash('sha256')
    let next = 0
    this.observeRead = async (offset: number, bytes: ArrayBuffer): Promise<void> => {
      if (offset !== next) throw new Error('changed')
      checksum.update(bytes)
      next += bytes.byteLength
      if (next !== this.size) return
      this.observeRead = undefined
      await this.unchanged()
      checked(checksum.digest().toLowerCase())
    }
  }

  async read(offset: number, length: number): Promise<ArrayBuffer> {
    if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(length) || offset < 0 ||
      length < 1 || length > MAX_PART || offset + length > this.size) throw new Error('range')
    this.guard()
    const bytes = new ArrayBuffer(length)
    let buffer = bytes
    let done = 0
    while (done < length) {
      const remainder = Math.min(buffer.byteLength, length - done)
      const count = await fs.read(this.file.fd, buffer, { offset: offset + done, length: remainder })
      this.guard()
      if (!Number.isInteger(count) || count < 1 || count > remainder) throw new Error('changed')
      if (done) new Uint8Array(bytes).set(new Uint8Array(buffer, 0, count), done)
      done += count
      if (done < length && buffer === bytes) buffer = new ArrayBuffer(Math.min(READ_SIZE, length - done))
    }
    if (this.observeRead) await this.observeRead(offset, bytes)
    return bytes
  }

  async readPart(offset: number, length: number): Promise<ArrayBuffer> {
    await this.unchanged()
    const bytes = await this.read(offset, length)
    await this.unchanged()
    return bytes
  }

  // Drive v1 identifies the exact file by hashing binary block digests.
  // PikPak uses a different boundary at 128 and 256 MiB than Xunlei.
  async gcid(platform: string): Promise<string> {
    let block = 0x40000
    if (platform === 'xunlei') {
      while (this.size / block > 0x200 && block < 0x200000) block *= 2
    } else if (platform === 'pikpak') {
      block = pikpakBlockSize(this.size)
    } else throw new Error('unsupported')
    const all = hash.createHash('sha1')
    for (let start = 0; start < this.size; start += block) {
      const piece = hash.createHash('sha1')
      const data = await this.read(start, Math.min(block, this.size - start))
      piece.update(data)
      all.update(gcidPartBytes(piece.digest()))
      this.report('检查文件', start + data.byteLength)
    }
    await this.unchanged()
    return all.digest().toUpperCase()
  }

  async sha256(): Promise<string> {
    const digest = hash.createHash('sha256')
    for (let start = 0; start < this.size; start += READ_SIZE) {
      const block = await this.read(start, Math.min(READ_SIZE, this.size - start))
      digest.update(block)
      this.report('检查文件', start + block.byteLength)
    }
    await this.unchanged()
    const value = digest.digest().toLowerCase()
    this.observeSha?.(value)
    this.observeSha = undefined
    return value
  }

  async hashes(baidu: boolean, md5Only: boolean = false, partSize: number = 0): Promise<FileHashes> {
    if (!Number.isSafeInteger(partSize) || partSize < 0 || partSize % READ_SIZE !== 0) throw new Error('range')
    const blockSize = baidu ? BAIDU_BLOCK : partSize
    if (blockSize > 0 && this.size > blockSize * 10000) throw new Error('large')
    const full = hash.createHash('md5')
    const sha1 = baidu || md5Only ? undefined : hash.createHash('sha1')
    let part = blockSize > 0 ? hash.createHash('md5') : undefined
    const blocks: string[] = []
    let slice = ''
    for (let offset = 0; offset < this.size; offset += READ_SIZE) {
      const data = await this.read(offset, Math.min(READ_SIZE, this.size - offset))
      full.update(data)
      sha1?.update(data)
      if (baidu && !offset) slice = wireMd5(data.slice(0, 256 * 1024))
      const end = offset + data.byteLength
      if (part) {
        part.update(data)
        if (end % blockSize === 0 || end === this.size) {
          blocks.push(part.digest().toLowerCase())
          part = end === this.size ? undefined : hash.createHash('md5')
        }
      }
      this.report('检查文件', end)
    }
    await this.unchanged()
    this.original = full.digest().toLowerCase()
    return { md5: this.original, sha1: sha1?.digest().toLowerCase() ?? '', slice, blocks }
  }
}

// RCP reads just the selected range of the already-open descriptor. Never
// reopen a pathname or buffer an entire 100/512 MiB mobile-cloud part.
export class SelectedBytes {
  private file: UploadFile
  private offset: number
  private end: number
  private reading: boolean = false

  constructor(file: UploadFile, start: number = 0, size: number = 0) {
    this.file = file
    this.offset = start
    this.end = size ? start + size : file.size
    if (this.end > file.size || this.end <= start || start < 0) throw new Error('range')
  }

  async read(max: number): Promise<ArrayBuffer> {
    if (this.offset === this.end) return new ArrayBuffer(0)
    if (this.reading || !Number.isSafeInteger(max) || max < 1) throw new Error('range')
    this.reading = true
    try {
      const bytes = await this.file.readPart(this.offset, Math.min(max, MAX_PART, this.end - this.offset))
      this.offset += bytes.byteLength
      return bytes
    } finally { this.reading = false }
  }

  async complete(): Promise<void> {
    if (this.offset !== this.end) throw new Error('receipt')
    await this.file.unchanged()
  }
}
