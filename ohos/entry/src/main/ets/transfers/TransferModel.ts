export enum Phase {
  Ready = '等待中',
  Running = '下载中',
  Waiting = '排队中',
  Paused = '已暂停',
  Done = '已完成',
  Failed = '下载失败',
  Lost = '任务已失效，请重新解析',
  Invalid = '本地文件缺失或不完整'
}

// Assign new jobs only. A missing grant in an old queue is never permission
// to publish a previously private download to the system Downloads folder.
export const SYSTEM_DOWNLOAD_LABEL = '下载 / 文析助手'
export enum Delivery {
  Pending = 'pending',
  Saving = 'saving',
  Saved = 'saved',
  Failed = 'failed',
  Review = 'review'
}

export interface SaveFolder {
  id: string
  label: string
  ino: string
  uri: string
}

export interface OriginalCheck {
  // Scoped comparison value, not the provider's raw checksum.
  expected: string
  lanes: number
  file?: string
  mismatch?: boolean
}

export class Download {
  tid: string = ''
  folderId?: string
  systemFolder?: boolean
  delivery?: Delivery
  savedName?: string
  platform: string = ''
  owner: string = ''
  rangeLanes: number = 0
  rangeMode: string = ''
  rangeReason: string = ''
  sourceExpired: boolean = false
  original?: string
  // Only a local, unissued original has this field. Zero selects automatic lanes.
  plannedLanes?: number
  requireOwner?: boolean
  integrity?: OriginalCheck
  verifiedFile?: string
  activeLanes: number = 0
  publishing: boolean = false
  peakLanes: number = 0
  usedLanes: number = 0
  httpStatus: number = 0
  httpVersion: string = ''
  timedRanges: number = 0
  tlsRanges: number = 0
  retries: number = 0
  retryLimit: number = 64
  transport: string = ''
  fast: boolean = false
  fastReason: string = ''
  temporary: string = ''
  batchId: string = ''
  batchTitle: string = ''
  expectedSize: number = 0
  relativePath: string = ''
  safePath?: string[]
  batchEmptyPaths?: string[][]
  batchStopped?: boolean
  batchFailed?: number
  batchAdded?: number
  file: string = ''
  name: string = ''
  phase: Phase = Phase.Ready
  received: number = 0
  total: number = 0
  rate: number = 0
  limit: number = 0
  wifi: boolean = false
  detail: string = ''
  sampleTime: number = 0
  busy: boolean = false
}

// Automatic limits follow the observed route. A stored limit alone does
// not distinguish an old default from a user's explicit choice.
export const connectionChoices: number[] = [0, 1, 4, 8, 16, 32, 64, 128, 256, 512]

export function lanesFor(platform: string, configured: number, wifi: boolean): number {
  let maximum = 1
  if (platform === 'quark_fast') return configured && connectionChoices.includes(configured) ? configured : 64
  if (platform === 'quark' || platform === 'uc') maximum = 512
  else if (['pan123', 'guangya', 'c139', 'tianyi', 'ilanzou', 'weiyun', 'wopan'].includes(platform)) maximum = 64
  else if (platform === 'pan115') maximum = 16
  else if (['aliyun', 'baidu', 'ctfile', 'xunlei', 'pikpak', 'feijipan'].includes(platform)) maximum = 8
  if (configured && connectionChoices.includes(configured)) return Math.min(maximum, configured)
  return wifi ? maximum : Math.min(maximum, maximum === 512 ? 64 : 16)
}

// Zero is automatic, -1 removes an override. A saved choice remains an
// upper bound, and changing it does not change an already queued job.
export function limitsFor(platform: string): number[] {
  if (!platform) return connectionChoices.slice()
  const cap = platform === 'quark_fast' ? 512 : lanesFor(platform, 0, true)
  if (cap <= 1) return []
  return [-1].concat(connectionChoices.filter((value: number) => value <= cap))
}

export function driveLimits(saved: Record<string, number> | undefined, except: string = ''): Record<string, number> {
  const limits: Record<string, number> = {}
  if (!saved || typeof saved !== 'object' || Array.isArray(saved)) return limits
  for (const id of Object.keys(saved)) {
    const value = saved[id]
    if (id && id !== except && value >= 0 && limitsFor(id).includes(value)) limits[id] = value
  }
  return limits
}

export class Options {
  downloadFolder?: string
  driveConnections: number = 0
  byDrive: Record<string, number> = {}
  quarkFast: boolean = true
  quarkGuest: boolean = false
  ucGuest: boolean = true
  temporaryShares: boolean = true
  connectionPolicy: number = 5
  parallel: boolean = false
  concurrency: number = 3
  crossTransferConcurrent: number = 3
  retryLimit: number = 64
  wifi: boolean = false
  limit: number = 0
}

export function active(p: Phase): boolean {
  return p === Phase.Waiting || p === Phase.Running
}

export function terminal(p: Phase): boolean {
  return p === Phase.Done || p === Phase.Lost || p === Phase.Invalid
}

export function assignFolder(item: Download, id?: string): void {
  if (terminal(item.phase)) return
  item.folderId = id || undefined
  item.systemFolder = id ? undefined : true
  item.delivery = Delivery.Pending
}

export function recoverDelivery(item: Download, folders: SaveFolder[]): void {
  // Once a move could have occurred we cannot infer failure from a missing
  // receipt. Only manual export may retry an uncertain result.
  if (item.delivery === Delivery.Saving) item.delivery = Delivery.Review
  if (item.delivery !== Delivery.Pending) {
    item.folderId = undefined
  } else if ((item.systemFolder === true ? !!item.folderId :
    !item.folderId || !folders.some((folder: SaveFolder) => folder.id === item.folderId)) ||
    item.phase === Phase.Lost || item.phase === Phase.Invalid) {
    item.folderId = undefined
    item.delivery = Delivery.Failed
  }
}

// The task is local before its system copy is published. Pending also
// labels future destinations, so it only protects the finished original.
export function savingDownload(item: Download): boolean {
  return item.delivery === Delivery.Saving || item.phase === Phase.Done && item.delivery === Delivery.Pending
}

export function deliveryNote(item: Download): string {
  if (item.phase !== Phase.Done) return ''
  if (item.delivery === Delivery.Review) return '请核对下载目录，应用内已保留原件'
  if (item.delivery === Delivery.Failed) return '仅保存在应用内，长按可导出'
  if (item.delivery === Delivery.Saved && item.savedName && item.savedName !== item.name) {
    return '已另存为 ' + item.savedName
  }
  return ''
}

export function canPause(p: Phase): boolean {
  return active(p) || p === Phase.Ready
}

export function canResume(p: Phase): boolean {
  return p === Phase.Paused || p === Phase.Failed
}

export enum DownloadFilter {
  All = '全部状态',
  Active = '进行中',
  Paused = '已暂停',
  Failed = '下载失败',
  Lost = '任务失效',
  Normal = '正常完成',
  Invalid = '文件异常',
  Delivery = '另存异常'
}

export function downloadFilters(tab: number): DownloadFilter[] {
  const choices: DownloadFilter[] = [DownloadFilter.All]
  if (tab !== 2) choices.push(DownloadFilter.Active, DownloadFilter.Paused, DownloadFilter.Failed, DownloadFilter.Lost)
  if (tab !== 1) choices.push(DownloadFilter.Normal, DownloadFilter.Invalid, DownloadFilter.Delivery)
  return choices
}

// Local availability is checked after transfer. A failed export still
// has a usable sandbox original; it is distinct from a missing original.
export function matchesDownload(item: Download, tab: number = 0, filter: DownloadFilter = DownloadFilter.All): boolean {
  if (savingDownload(item)) {
    return tab !== 2 && (filter === DownloadFilter.All || filter === DownloadFilter.Active)
  }
  const finished = item.phase === Phase.Done || item.phase === Phase.Invalid
  if (tab === 1 && finished || tab === 2 && !finished) return false
  if (filter === DownloadFilter.All) return true
  if (item.phase === Phase.Invalid) return filter === DownloadFilter.Invalid
  if (item.phase === Phase.Done) {
    const delivery = item.delivery === Delivery.Failed || item.delivery === Delivery.Review
    return filter === (delivery ? DownloadFilter.Delivery : DownloadFilter.Normal)
  }
  if (item.phase === Phase.Paused) return filter === DownloadFilter.Paused
  if (item.phase === Phase.Failed) return filter === DownloadFilter.Failed
  if (item.phase === Phase.Lost) return filter === DownloadFilter.Lost
  return filter === DownloadFilter.Active && canPause(item.phase)
}

export function displaySize(bytes: number): string {
  if (bytes <= 0 || !Number.isFinite(bytes)) return '0 B'
  const units = ['B', 'KB', 'MB', 'GB', 'TB']
  let i = 0
  while (bytes >= 1024 && i < units.length - 1) {
    bytes /= 1024
    i++
  }
  return bytes.toFixed(i === 0 ? 0 : 1) + ' ' + units[i]
}

export function checkedUrl(input: string): string {
  const url = input.trim().split('#')[0]
  if (!/^https?:\/\/[^\/\s?#@\\]+(?:[\/?][^\s\\]*)?$/i.test(url) ||
    /[\x00-\x1F\x7F]/.test(url) || url.length > 8192) {
    throw new Error('请提供有效的 HTTP 或 HTTPS 下载链接')
  }
  return url
}

export function safeName(input: string, url: string): string {
  const path = url.split(/[?#]/)[0]
  let name = input.trim()
  if (!name || /^https?:\/\//i.test(name)) {
    name = path.indexOf('/', path.indexOf('://') + 3) < 0 ? '' : path.slice(path.lastIndexOf('/') + 1)
    try {
      name = decodeURIComponent(name)
    } catch (_) {
      // Keep malformed percent sequences as literal filename characters.
    }
  }
  name = name.split(/[?#]/)[0].replace(/[\\/:*"<>|\x00-\x1F\x7F\u202A-\u202E\u2066-\u2069]/g, '_')
    .replace(/^\.+|[.\s]+$/g, '').trim()
  if (!name) return 'download.bin'
  if (name.length <= 64) return name
  const suffix = /\.[A-Za-z0-9]{1,10}$/.exec(name)
  const ext = suffix ? suffix[0] : ''
  return name.slice(0, 64 - ext.length).replace(/[\uD800-\uDBFF]$/, '') + ext
}

interface RatePoint { time: number, bytes: number }
// The queue stores progress, never a speed history. Each running job keeps at
// most eleven cumulative samples, independent of the UI's refresh cadence.
const rateWindows: WeakMap<Download, RatePoint[]> = new WeakMap()

export function resetRate(item: Download): void {
  rateWindows.delete(item)
  item.rate = 0
  item.sampleTime = 0
}

export function sample(item: Download, bytes: number, now: number): void {
  const previous = item.received
  const elapsed = now - item.sampleTime
  item.received = bytes
  // Polling unchanged system progress must never start a new sampling period.
  const resumed = elapsed > 8000 && bytes > previous
  if (item.phase !== Phase.Running || !item.sampleTime || elapsed < 0 || resumed || bytes < previous) {
    resetRate(item)
    if (item.phase === Phase.Running) item.sampleTime = now
    return
  }
  if (elapsed >= 2000) {
    // Discard the old burst but count the idle time before the next byte.
    rateWindows.delete(item)
    item.rate = 0
  }
  if (bytes === previous) return
  let points = rateWindows.get(item)
  if (!points) {
    points = [{ time: item.sampleTime, bytes: previous }]
    rateWindows.set(item, points)
  }
  item.sampleTime = now
  if (now - points[points.length - 1].time < 500) return
  points.push({ time: now, bytes })
  // As in Gopeed, retain exactly five seconds of real elapsed time. Only
  // the oldest interval can cross the cutoff; trim its bytes proportionally.
  const cutoff = now - 5000
  while (points.length > 2 && points[1].time <= cutoff) points.shift()
  const first = points[0]
  const next = points[1]
  const start = Math.max(first.time, cutoff)
  const skipped = (next.bytes - first.bytes) * (start - first.time) / (next.time - first.time)
  item.rate = Math.floor((bytes - first.bytes - skipped) * 1000 / (now - start))
}

export function isMedia(name: string): boolean {
  return /\.(mp4|mkv|mov|m4v|avi|webm|flv|wmv|m4a|wav|aac|ogg|flac|mp3|ape|amr|ts|opus|3gp)$/i.test(name)
}

export class ByteSlice {
  first: number
  last: number
  constructor(first: number, last: number) { this.first = first; this.last = last }
}

export function sliceAt(index: number, total: number, chunk: number): ByteSlice {
  return new ByteSlice(index * chunk, Math.min((index + 1) * chunk, total) - 1)
}

export function rangeTotal(value: string, tag: string): number {
  if (!/^"[^"\r\n]+"$/.test(tag)) return 0
  const match = /^bytes 0-0\/(\d+)$/i.exec(value)
  if (!match) return 0
  const total = Number(match[1])
  return Number.isSafeInteger(total) ? total : 0
}

// The range engine owns these headers. In particular, a stale If-Range
// from another request must not survive a retry of the initial probe.
export function rangeHeaders(original: Record<string, string>, validator: string): Record<string, string> {
  const headers: Record<string, string> = { 'Accept-Encoding': 'identity' }
  for (const key of Object.keys(original)) {
    const field = key.toLowerCase()
    if (field !== 'range' && field !== 'if-range' && field !== 'accept-encoding') headers[key] = original[key]
  }
  if (validator) headers['If-Range'] = validator
  return headers
}

export function validResponse(value: string, length: number, piece: ByteSlice, total: number): boolean {
  return value.toLowerCase() === 'bytes ' + piece.first + '-' + piece.last + '/' + total &&
    length === piece.last - piece.first + 1
}
