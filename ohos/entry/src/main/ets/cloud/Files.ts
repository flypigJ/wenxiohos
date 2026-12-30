export interface DriveFile {
  name: string
  id: string
  folder: boolean
  bytes: number
  exactBytes?: boolean
  download: string
  // An explicit denial is different from an absent or login-gated link.
  downloadBlocked?: boolean
  restoreBlocked?: boolean
  modified?: number
  thumbnail?: string
  grant?: string
  contentRevision?: string
  // An unmodified provider digest of the original, never a download token.
  md5?: string
  space?: boolean
  spaceId?: string
  readOnly?: boolean
}
export interface DriveSource {
  url: string
  headers: Record<string, string>
  bytes?: number
}

// Keep missing lengths distinct from empty files. Do not coerce booleans,
// exponential notation or numbers too large to address exactly.
export function exactLength(value: Object | undefined): number | undefined {
  if (typeof value !== 'number' && (typeof value !== 'string' || !/^\d+$/.test(value))) return undefined
  const length = Number(value)
  return Number.isSafeInteger(length) && length >= 0 ? length : undefined
}

// Quark and UC use number, boolean and decimal string variants across
// directory listings, personal tickets and public share tickets.
export interface QuarkMetadata {
  dir?: boolean | number | string
  isdir?: boolean | number | string
  size?: number | string
  fsize?: number | string
}

export function quarkFolder(row: QuarkMetadata): boolean {
  return row.dir === true || row.dir === 1 || row.dir === '1' || row.dir === 'true' ||
    row.isdir === true || row.isdir === 1 || row.isdir === '1' || row.isdir === 'true'
}

export function quarkLength(row: QuarkMetadata): number | undefined {
  const size = exactLength(row.size ?? row.fsize)
  if (row.size !== undefined && row.fsize !== undefined && exactLength(row.fsize) !== size) return undefined
  return size
}

export function ticketLength(row: QuarkMetadata, file: DriveFile, required: boolean): number | undefined {
  const size = quarkLength(row)
  if (quarkFolder(row) || (size === undefined ?
    required || row.size !== undefined || row.fsize !== undefined :
    (file.bytes > 0 || file.exactBytes === true) && size !== file.bytes)) {
    throw new Error('下载文件大小不匹配，请刷新后重试')
  }
  return size
}

export function contentMd5(value: string): string {
  return typeof value === 'string' && /^[a-f0-9]{32}$/i.test(value) ? value.toLowerCase() : ''
}

// Match lib/core/natural_name.dart. Keep the display name unchanged and
// release each key with its row, including when a directory leaves history.
type Romanize = (han: string) => string
interface NameParts {
  source: string
  romanize?: Romanize
  parts: string[]
}
const nameParts: WeakMap<DriveFile, NameParts> = new WeakMap()
let nameCollator: Intl.Collator | undefined = undefined

function episodeNumber(value: string): string {
  const digits = value.replace(/[零〇一二两三四五六七八九]/g, (c: string) =>
    c === '〇' ? '0' : c === '两' ? '2' : String('零一二三四五六七八九'.indexOf(c)))
  if (!/[十百千]/.test(digits)) return digits
  let total = 0
  let part = 0
  for (const c of digits) {
    const unit = c === '十' ? 10 : c === '百' ? 100 : c === '千' ? 1000 : 0
    if (unit) {
      total += (part || 1) * unit
      part = 0
    } else part = part * 10 + Number(c)
  }
  return Number.isSafeInteger(total + part) ? String(total + part) : value
}

function naturalName(file: DriveFile, romanize?: Romanize): NameParts {
  const cached = nameParts.get(file)
  if (cached && cached.source === file.name && cached.romanize === romanize) return cached
  let key = file.name.toLowerCase().replace(/第\s*([零〇一二两三四五六七八九十百千]+)\s*([集话章期部季])/g,
    (_match: string, digits: string, suffix: string) => '第' + episodeNumber(digits) + suffix)
  if (romanize) {
    // Convert complete runs for polyphonic phrases. Preserve all punctuation,
    // whitespace outside Han runs, emoji and non-Chinese scripts.
    key = key.replace(/[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+/g, (han: string) =>
      romanize(han).replace(/\s+/g, '').toLowerCase() || han)
  }
  const parts = (key.match(/\d+|\D+/g) ?? []).map((part: string) => part.replace(/^0+(?=\d)/, ''))
  const result: NameParts = { source: file.name, romanize, parts }
  nameParts.set(file, result)
  return result
}

function compareName(left: DriveFile, right: DriveFile, romanize?: Romanize): number {
  const a = naturalName(left, romanize).parts
  const b = naturalName(right, romanize).parts
  for (let i = 0; i < Math.min(a.length, b.length); i++) {
    const x = a[i]
    const y = b[i]
    if (x === y) continue
    const leftNumber = x[0] >= '0' && x[0] <= '9'
    const rightNumber = y[0] >= '0' && y[0] <= '9'
    if (leftNumber && rightNumber) {
      // Compare digit runs as strings so long sequence numbers retain precision.
      return x.length - y.length || (x < y ? -1 : 1)
    }
    // Keep numeric runs together even when the locale would interleave
    // full-width characters or punctuation with individual ASCII digits.
    const l = leftNumber ? '0' : x
    const r = rightNumber ? '0' : y
    if (!nameCollator) nameCollator = new Intl.Collator('zh-Hans-CN-u-co-pinyin')
    return nameCollator.compare(l, r) || (l < r ? -1 : 1)
  }
  return a.length - b.length
}

export type FileOrder = '名称' | '类型' | '时间' | '大小'

export function fileType(name: string): string {
  const offset = name.lastIndexOf('.')
  return offset < 0 ? '' : name.substring(offset + 1).toLowerCase()
}

// Providers return Unix seconds, milliseconds or ISO dates. Missing dates stay
// unknown, so a refresh never makes old files look newly modified.
export function fileTime(value?: string | number): number | undefined {
  if (!value) return undefined
  const raw = String(value).trim()
  let ms = 0
  if (/^\d{9,10}$/.test(raw)) ms = Number(raw) * 1000
  else if (/^\d{12,13}$/.test(raw)) ms = Number(raw)
  else if (/^\d{4}[-/]\d{1,2}[-/]\d{1,2}(?:[T ]|$)/.test(raw)) ms = Date.parse(raw)
  return ms > 0 && Number.isFinite(ms) ? ms : undefined
}

function two(n: number): string {
  return n < 10 ? '0' + n : n.toString()
}

export function fileDate(ms?: number): string {
  if (!ms) return ''
  const date = new Date(ms)
  return date.getFullYear() + '/' + two(date.getMonth() + 1) + '/' + two(date.getDate()) +
    ' ' + two(date.getHours()) + ':' + two(date.getMinutes())
}

export function filterFiles(files: DriveFile[], query: string, order: FileOrder, reverse: boolean,
  romanize?: Romanize): DriveFile[] {
  const word = query.toLowerCase().trim()
  return files.filter((f: DriveFile) => f.name.toLowerCase().includes(word)).sort((a: DriveFile, b: DriveFile) => {
    if (a.folder !== b.folder) return a.folder ? -1 : 1
    let diff = 0
    if (order === '时间') {
      if (!!a.modified !== !!b.modified) return a.modified ? -1 : 1
      diff = a.modified && b.modified ? a.modified - b.modified : compareName(a, b, romanize)
    } else if (order === '大小') diff = a.bytes - b.bytes
    else if (order === '类型' && !a.folder) diff = fileType(a.name).localeCompare(fileType(b.name))
    else if (order === '名称') diff = compareName(a, b, romanize)
    if (order === '类型' && !diff) return compareName(a, b, romanize)
    return reverse ? -diff : diff
  })
}

export interface RepoRoute {
  base: string
  root: string
  ref: string
  release: boolean
}
export function githubRoute(url: string): RepoRoute {
  const match = /^https?:\/\/(?:www\.)?github\.com\/([a-z0-9-]+)\/([a-z0-9_.-]+)([^?#]*)/i.exec(url)
  if (!match || /^\.{1,2}$/.test(match[2])) throw new Error('请输入 GitHub 仓库或发行版地址')
  const base = 'https://api.github.com/repos/' + match[1] + '/' + match[2].replace(/\.git$/, '')
  const parts = match[3].split('/').filter((part: string) => part.length > 0)
  const release = parts[0] === 'releases'
  if (release) {
    const tag = parts[1] === 'tag' && parts[2] ? 'tags/' + parts.slice(2).join('/') : 'latest'
    return { base, root: tag, ref: '', release }
  }
  if (parts.length > 0 && parts[0] !== 'tree' && parts[0] !== 'blob') throw new Error('请使用文件目录、文件或发行版地址')
  return { base, root: parts.slice(2).map((p: string) => decodeURIComponent(p)).join('/'),
    ref: decodeURIComponent(parts[1] ?? ''), release }
}

export function changeDirection(before: number, after: number): number {
  if (before === after) return 0
  return after > before ? 1 : -1
}

export function fileKey(item: DriveFile): string {
  return (item.folder ? 'd:' : 'f:') + item.id
}

export function sameFile(left: DriveFile, right: DriveFile): boolean {
  return left.folder === right.folder && left.id === right.id
}

// A destination must come from the current account's visible folder tree.
// Moving a folder into itself or into one of its descendants is never valid.
export function destinationIssue(selection: DriveFile[], source: string, path: DriveFile[], entries: DriveFile[],
  wholePackage: boolean = false, copying: boolean = false): string {
  const target = path.length ? path[path.length - 1].id : '0'
  if (path.some((file: DriveFile) => file.readOnly) || selection.some((file: DriveFile) => file.readOnly)) {
    return '此空间仅供浏览'
  }
  if (entries.some((file: DriveFile) => file.space)) return '请选择要存放的网盘空间'
  if (selection.some((file: DriveFile) => file.space)) return '无法移动网盘空间'
  if (!selection.length || !target) return '请选择文件'
  if (source && target === source) return '已在当前文件夹'
  if (source && path.some((dir: DriveFile) => selection.some((item: DriveFile) => sameFile(item, dir)))) {
    return '无法移入自身或其子文件夹'
  }
  // A package title is not the name of an item in the destination.
  if (wholePackage && !source) return ''
  if (copying) {
    const selected = new Map<string, DriveFile>()
    for (const item of selection) {
      const key = item.name.normalize('NFC').toLowerCase()
      if (selected.has(key)) return '所选项目有重名'
      selected.set(key, item)
    }
    const seen = new Set<string>()
    for (const item of entries) {
      const key = item.name.normalize('NFC').toLowerCase()
      const original = selected.get(key)
      if (!original) continue
      if (seen.has(key) || !item.folder || !original.folder || item.readOnly || !item.id ||
        item.name !== original.name) return '目标目录已有同名项目'
      seen.add(key)
    }
    return ''
  }
  const names = new Set(selection.map((file: DriveFile) => file.name))
  if (entries.some((file: DriveFile) => names.has(file.name))) return '目标目录已有同名项目'
  return ''
}
