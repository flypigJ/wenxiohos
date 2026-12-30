// AGPL-3.0-only. Shared by explicit folder export and the selected download directory.
// Never use a display path or a provider URL to open a file.
import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit'
import { batchName } from './Folder'

const READ = fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK
const WRITE = fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK
export const UUID = /^(?:[0-9a-f]{32}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/i

function absolute(path: string): boolean {
  return path.startsWith('/') && !/[\\\x00-\x1f\x7f]/.test(path) &&
    path.slice(1).split('/').every((part: string) => !!part && part !== '.' && part !== '..')
}

export function checkParts(parts: string[]): void {
  if (!Array.isArray(parts) || !parts.length || parts.length > 33) throw new Error('export-path')
  for (const part of parts) {
    if (typeof part !== 'string' || !part || part.length > 72 || part !== batchName(part)) throw new Error('export-path')
    try { encodeURIComponent(part) } catch { throw new Error('export-path') }
  }
}

export interface Payload {
  path: string
  parts: string[]
  bytes: number
  stat?: fs.Stat
}

export class ExportDirectory {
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

  // A later download in the same selected folder may share parent components.
  // Never descend through a link, including after a long staging copy.
  async child(name: string, guard: () => void): Promise<ExportDirectory> {
    const path = this.path + '/' + name
    await this.check()
    guard()
    if (!await fs.access(path)) {
      try { return await this.create(name, guard) } catch (error) {
        // A file and an empty sibling may need the same parent at once.
        if ((error as BusinessError).code !== 13900015) throw error as Error
        guard()
        await this.check()
      }
    }
    const child = new ExportDirectory(path, await fs.lstat(path), this)
    await child.check()
    return child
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

export async function selectedDirectory(context: common.UIAbilityContext): Promise<ExportDirectory | undefined> {
  const uri = await selectFolderUri(context)
  return uri ? openFolder(context, uri) : undefined
}

export function canSelectFolder(): boolean {
  return canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')
}

export async function selectFolderUri(context: common.UIAbilityContext): Promise<string | undefined> {
  if (!canSelectFolder()) throw new Error('export-unsupported')
  const options = new picker.DocumentSelectOptions()
  options.maxSelectNumber = 1
  options.selectMode = picker.DocumentSelectMode.FOLDER
  const uris = await new picker.DocumentViewPicker(context).select(options)
  if (!uris.length) return undefined
  if (uris.length !== 1) throw new Error('export-path')
  return uris[0].replace(/\/+$/, '')
}

export function checkFolderUri(uri: string): void {
  const prefix = 'file://docs/'
  if (!uri.startsWith(prefix) || uri.length > 8192 || /[?#\\\x00-\x1f\x7f]/.test(uri) ||
    new fileUri.FileUri(uri).isRemoteUri()) throw new Error('export-path')
  for (const segment of uri.slice(prefix.length).split('/')) {
    const part = decodeURIComponent(segment)
    if (!part || part === '.' || part === '..' || /[/\\\x00-\x1f\x7f]/.test(part)) throw new Error('export-path')
  }
}

export async function openFolder(context: common.UIAbilityContext, uri: string): Promise<ExportDirectory> {
  checkFolderUri(uri)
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

export function sameSource(entry: Payload, stat: fs.Stat): boolean {
  const before = entry.stat
  return stat.isFile() && !stat.isSymbolicLink() && stat.size === entry.bytes &&
    (!before || before.ino === stat.ino && before.mtime === stat.mtime && before.ctime === stat.ctime &&
      before.mtimeNs === stat.mtimeNs && before.ctimeNs === stat.ctimeNs)
}

export class FolderWriter {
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

  async copy(entry: Payload, beforeSave?: (name: string) => Promise<void>): Promise<void> {
    const parent = await this.directory(entry.parts.slice(0, -1))
    const requested = entry.parts[entry.parts.length - 1]
    let name = requested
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
      if (beforeSave) {
        await parent.check()
        for (let i = 1; await fs.access(parent.path + '/' + name); i++) {
          if (i > 1000) throw new Error('export-write')
          name = batchName(requested, ' (' + i + ')')
        }
        await beforeSave(name)
      }
      const target = parent.path + '/' + name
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
