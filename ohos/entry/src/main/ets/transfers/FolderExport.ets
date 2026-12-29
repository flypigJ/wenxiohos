// AGPL-3.0-only. One temporary folder grant for this explicit export.
// Never use a display path or a provider URL to open a file.
import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit'
import { batchName, sections, TransferSection } from './Folder'
import { Queue } from './Queue'
import { Download, Phase } from './TransferModel'

const READ = fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK
const WRITE = fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK
const UUID = /^(?:[0-9a-f]{32}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/i

function absolute(path: string): boolean {
  return path.startsWith('/') && !/[\\\x00-\x1f\x7f]/.test(path) &&
    path.slice(1).split('/').every((part: string) => !!part && part !== '.' && part !== '..')
}

function checkParts(parts: string[]): void {
  if (!Array.isArray(parts) || !parts.length || parts.length > 33) throw new Error('export-path')
  for (const part of parts) {
    if (typeof part !== 'string' || !part || part.length > 72 || part !== batchName(part)) throw new Error('export-path')
    try { encodeURIComponent(part) } catch { throw new Error('export-path') }
  }
}

interface Payload {
  path: string
  parts: string[]
  bytes: number
  stat?: fs.Stat
}

class ExportPlan {
  readonly title: string
  readonly files: Payload[] = []
  readonly empty: string[][] = []
  private names: Map<string, string> = new Map()

  constructor(root: string, batch: TransferSection) {
    this.title = batchName(batch.title)
    const local = new Set<string>()
    const first = batch.items[0]
    for (const item of batch.items) {
      const separator = item.file.indexOf('_')
      const path = Queue.path(item)
      if (item.phase !== Phase.Done || item.platform !== first.platform || item.owner !== first.owner ||
        item.batchTitle !== first.batchTitle || local.has(path) || path !== root + '/' + item.file ||
        separator < 1 || !UUID.test(item.file.slice(0, separator)) || item.file.slice(separator + 1) !== item.name ||
        !item.name || /[/\\\x00-\x1f\x7f]/.test(item.name) || !Number.isSafeInteger(item.received) ||
        item.received < 0 || item.received !== item.total || item.expectedSize > 0 && item.received !== item.expectedSize) {
        throw new Error('export-source')
      }
      local.add(path)
      const parts = item.safePath
      if (!parts) throw new Error('export-path')
      checkParts(parts)
      this.files.push({ path, bytes: item.received, parts: parts.slice() })
    }
    for (const parts of batch.emptyPaths) {
      checkParts(parts)
      this.empty.push(parts.slice())
    }
    const paths = this.files.map((file: Payload) => file.parts).concat(this.empty)
    const commonRoot = paths.every((parts: string[]) => parts.length > 1 && parts[0] === this.title)
    for (const parts of paths) {
      if (commonRoot) parts.shift()
      this.reserve(parts)
    }
  }

  // A path can prefix another path only if it is an actual parent. An empty
  // folder, a file or a different spelling on a case-insensitive volume cannot.
  private reserve(parts: string[]): void {
    let path = ''
    for (let i = 0; i < parts.length; i++) {
      path += '/' + parts[i]
      const key = path.toLowerCase()
      const existing = this.names.get(key)
      const last = i + 1 === parts.length
      if (existing !== undefined && (last || existing !== path)) throw new Error('export-path')
      this.names.set(key, last ? '' : path)
    }
  }
}

class ExportDirectory {
  readonly path: string
  readonly ino: bigint
  readonly parent?: ExportDirectory

  constructor(path: string, stat: fs.Stat, parent?: ExportDirectory) {
    if (!absolute(path) || !stat.isDirectory() || stat.isSymbolicLink()) throw new Error('export-path')
    this.path = path
    this.ino = stat.ino
    this.parent = parent
  }

  async check(): Promise<void> {
    if (this.parent) await this.parent.check()
    const stat = await fs.lstat(this.path)
    if (!stat.isDirectory() || stat.isSymbolicLink() || stat.ino !== this.ino) throw new Error('export-path')
  }

  async create(name: string, guard: () => void, unique: boolean = false): Promise<ExportDirectory> {
    for (let i = 0; i < (unique ? 1000 : 1); i++) {
      const target = this.path + '/' + (i ? batchName(name, ' (' + i + ')') : name)
      guard()
      await this.check()
      if (unique && await fs.access(target)) continue
      guard()
      // mkdir is non-recursive: never merge with an existing directory.
      await fs.mkdir(target)
      const result = new ExportDirectory(target, await fs.lstat(target), this)
      await result.check()
      return result
    }
    throw new Error('export-path')
  }
}

async function selectedDirectory(context: common.UIAbilityContext): Promise<ExportDirectory | undefined> {
  if (!canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) throw new Error('export-unsupported')
  const options = new picker.DocumentSelectOptions()
  options.maxSelectNumber = 1
  options.selectMode = picker.DocumentSelectMode.FOLDER
  const uris = await new picker.DocumentViewPicker(context).select(options)
  if (!uris.length) return undefined
  const uri = uris[0].replace(/\/+$/, '')
  const prefix = 'file://docs/'
  if (uris.length !== 1 || !uri.startsWith(prefix) || /[?#\\\x00-\x1f\x7f]/.test(uri) ||
    new fileUri.FileUri(uri).isRemoteUri()) throw new Error('export-path')
  for (const segment of uri.slice(prefix.length).split('/')) {
    const part = decodeURIComponent(segment)
    if (!part || part === '.' || part === '..' || /[/\\\x00-\x1f\x7f]/.test(part)) throw new Error('export-path')
  }
  const handle = await fs.open(uri, READ | fs.OpenMode.DIR)
  try {
    const path = handle.path.replace(/\/+$/, '')
    const dir = new ExportDirectory(path, await fs.stat(handle.fd))
    if (!path.endsWith('/' + handle.name) || path === context.filesDir || path.startsWith(context.filesDir + '/') ||
      path === context.cacheDir || path.startsWith(context.cacheDir + '/')) throw new Error('export-path')
    await dir.check()
    return dir
  } finally { await fs.close(handle) }
}

function sameSource(entry: Payload, stat: fs.Stat): boolean {
  const before = entry.stat
  return stat.isFile() && !stat.isSymbolicLink() && stat.size === entry.bytes &&
    (!before || before.ino === stat.ino && before.mtime === stat.mtime && before.ctime === stat.ctime &&
      before.mtimeNs === stat.mtimeNs && before.ctimeNs === stat.ctimeNs)
}

class FolderWriter {
  private readonly root: ExportDirectory
  private readonly cache: ExportDirectory
  private readonly downloads: ExportDirectory
  private readonly guard: () => void
  private readonly dirs: Map<string, ExportDirectory> = new Map()

  constructor(root: ExportDirectory, cache: ExportDirectory, downloads: ExportDirectory, guard: () => void) {
    this.root = root
    this.cache = cache
    this.downloads = downloads
    this.guard = guard
  }

  async directory(parts: string[]): Promise<ExportDirectory> {
    let dir = this.root
    let key = ''
    for (const name of parts) {
      key += '/' + name
      const existing = this.dirs.get(key)
      dir = existing ?? await dir.create(name, this.guard)
      this.dirs.set(key, dir)
    }
    return dir
  }

  async copy(entry: Payload): Promise<void> {
    const parent = await this.directory(entry.parts.slice(0, -1))
    const target = parent.path + '/' + entry.parts[entry.parts.length - 1]
    const temporary = this.cache.path + '/wenxi-folder-' + util.generateRandomUUID(true) + '.tmp'
    await this.cache.check()
    await this.downloads.check()
    this.guard()
    const source = await fs.open(entry.path, READ)
    let staged: fs.Stat | undefined
    try {
      if (source.path !== entry.path || !sameSource(entry, await fs.stat(source.fd))) throw new Error('export-source')
      if (await fs.access(temporary)) throw new Error('export-write')
      this.guard()
      const output = await fs.open(temporary, WRITE)
      try {
        const stat = await fs.stat(output.fd)
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size || output.path !== temporary) throw new Error('export-write')
        staged = stat
        await fs.copyFile(source.fd, output.fd)
        await fs.fsync(output.fd)
        if ((await fs.stat(output.fd)).size !== entry.bytes) throw new Error('export-write')
        if (!sameSource(entry, await fs.stat(source.fd))) throw new Error('export-source')
      } finally { await fs.close(output) }
      await this.cache.check()
      const bytes = await fs.lstat(temporary)
      if (bytes.ino !== staged.ino || !bytes.isFile() || bytes.isSymbolicLink() || bytes.size !== entry.bytes) {
        throw new Error('export-write')
      }
      await parent.check()
      this.guard()
      // Mode 1 fails if the destination exists. Never truncate a user file.
      await fs.moveFile(temporary, target, 1)
      staged = undefined
      const saved = await fs.lstat(target)
      if (!saved.isFile() || saved.isSymbolicLink() || saved.size !== entry.bytes) throw new Error('export-write')
    } finally {
      try { await fs.close(source) }
      finally {
        if (staged) {
          await this.cache.check()
          const pending = await fs.lstat(temporary)
          if (pending.isFile() && !pending.isSymbolicLink() && pending.ino === staged.ino) await fs.unlink(temporary)
        }
      }
    }
  }
}

export class FolderExport {
  static async save(context: common.UIAbilityContext, group: TransferSection,
    current: () => boolean = () => true, progress: (done: number, total: number) => void = () => {}): Promise<number> {
    const rows = Queue.all().filter((item: Download) => !!item.batchId && item.batchId === group.id)
    const batch = sections(rows)[0]
    if (!batch || !batch.title || batch.title !== group.title || batch.stopped || batch.failed ||
      batch.done !== batch.count || batch.count !== group.count || rows.length !== group.items.length ||
      rows.length > 10000 || batch.emptyPaths.length > 10000) throw new Error('export-source')
    const selected = new Set<string>(group.items.map((item: Download) => item.tid))
    if (selected.size !== rows.length || rows.some((item: Download) => !selected.delete(item.tid))) {
      throw new Error('export-source')
    }
    if (rows.some((item: Download) => item.busy)) throw new Error('export-busy')
    const guard = (): void => { if (!current()) throw new Error('export-stopped') }
    const dir = context.filesDir + '/transfers'
    const plan = new ExportPlan(dir, batch)
    let done = 0
    let fallback = 'export-path'
    for (const item of rows) item.busy = true
    try {
      guard()
      const destination = await selectedDirectory(context)
      if (!destination) return 0
      guard()
      fallback = 'export-source'
      const home = new ExportDirectory(context.filesDir, await fs.lstat(context.filesDir))
      const downloads = new ExportDirectory(dir, await fs.lstat(dir), home)
      const cache = new ExportDirectory(context.cacheDir, await fs.lstat(context.cacheDir))
      for (const file of plan.files) {
        guard()
        const stat = await fs.lstat(file.path)
        if (!sameSource(file, stat)) throw new Error('export-source')
        file.stat = stat
      }
      fallback = 'export-write'
      const root = await destination.create(plan.title, guard, true)
      const writer = new FolderWriter(root, cache, downloads, guard)
      for (const parts of plan.empty) await writer.directory(parts)
      for (const file of plan.files) {
        guard()
        await writer.copy(file)
        progress(++done, plan.files.length)
      }
      return done
    } catch (error) {
      if (done) throw new Error('export-partial')
      const reason = (error as Error)?.message ?? ''
      throw new Error(['export-path', 'export-unsupported', 'export-stopped', 'export-source', 'export-write']
        .includes(reason) ? reason : fallback)
    } finally {
      for (const item of rows) item.busy = false
    }
  }
}
