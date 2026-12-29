// AGPL-3.0-only. An in-memory snapshot of only the system picker's selection.
// Snapshot the entire directory before issuing the first remote write.
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { checkLocal, sameStat, validName } from './UploadFile'
import { pickedUri } from './PersonalUpload'

const MAX_ENTRIES = 10000
const MAX_DEPTH = 64

export class UploadNode {
  readonly name: string
  readonly source: string
  readonly stat: fs.Stat
  readonly parent?: UploadNode
  readonly depth: number
  readonly length: number
  remote: string = ''
  identity: string = ''

  constructor(name: string, source: string, stat: fs.Stat, parent?: UploadNode) {
    if (!validName(name)) throw new Error('name')
    if (!stat.isDirectory()) checkLocal(stat)
    this.name = name
    this.source = source
    this.stat = stat
    this.parent = parent
    this.depth = (parent?.depth ?? 0) + 1
    this.length = (parent?.length ?? 0) + name.length + 1
    if (this.depth > MAX_DEPTH || this.length > 2048) throw new Error('tree')
  }

  async checkPath(guard: () => void): Promise<void> {
    let node: UploadNode | undefined = this
    while (node) {
      guard()
      const stat = await fs.lstat(node.source)
      guard()
      if (stat.isSymbolicLink() || stat.isDirectory() !== node.stat.isDirectory() ||
        !sameStat(node.stat, stat)) throw new Error('changed')
      node = node.parent
    }
  }

  async open(guard: () => void): Promise<fs.File> {
    if (this.parent) await this.checkPath(guard)
    guard()
    const file = await fs.open(this.source, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK)
    try {
      guard()
      const stat = await fs.stat(file.fd)
      guard()
      checkLocal(stat)
      if (file.name !== this.name || !sameStat(this.stat, stat)) throw new Error('changed')
      if (this.parent) await this.parent.checkPath(guard)
      return file
    } catch (err) {
      try { await fs.close(file) } catch {}
      throw err as Error
    }
  }
}

export class UploadSelection {
  readonly root: UploadNode
  directories: UploadNode[] = []
  files: UploadNode[] = []
  total: number = 0
  skipped: number = 0
  private scanned: boolean = false

  private constructor(root: UploadNode) {
    this.root = root
    if (!root.stat.isDirectory()) {
      this.files = [root]
      this.total = root.stat.size
      this.scanned = true
    }
  }

  static async inspect(uri: string, folder: boolean, guard: () => void): Promise<UploadSelection> {
    guard()
    const value = folder && uri.endsWith('/') ? uri.slice(0, -1) : uri
    if (!pickedUri(value) || (folder && !value.startsWith('file://docs/')) ||
      new fileUri.FileUri(value).isRemoteUri()) throw new Error('local')
    const mode = fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK |
      (folder ? fs.OpenMode.DIR : 0)
    const file = await fs.open(value, mode)
    try {
      guard()
      const stat = await fs.stat(file.fd)
      guard()
      if (stat.isDirectory() !== folder || stat.isSymbolicLink()) throw new Error('local')
      const path = folder ? file.path.replace(/\/+$/, '') : value
      if (folder && (!path.startsWith('/') || !path.endsWith('/' + file.name) ||
        path.slice(1).split('/').some((part: string) => !part || part === '.' || part === '..'))) throw new Error('grant')
      return new UploadSelection(new UploadNode(file.name, path, stat))
    } finally {
      try { await fs.close(file) } catch {}
    }
  }

  async scan(guard: () => void): Promise<void> {
    if (this.scanned) return
    const dirs: UploadNode[] = [this.root]
    const files: UploadNode[] = []
    let visited = 1
    let total = 0
    let skipped = 0
    for (let i = 0; i < dirs.length; i++) {
      const parent = dirs[i]
      await parent.checkPath(guard)
      guard()
      const children = await fs.listFile(parent.source, { recursion: false, listNum: MAX_ENTRIES - visited + 1 })
      guard()
      visited += children.length
      if (visited > MAX_ENTRIES) throw new Error('tree')
      const names = new Set<string>()
      for (const name of children) {
        if (!validName(name)) throw new Error('name')
        const folded = name.normalize('NFC').toLowerCase()
        if (names.has(folded)) throw new Error('duplicate')
        names.add(folded)
        const path = parent.source + '/' + name
        guard()
        const stat = await fs.lstat(path)
        guard()
        if (stat.isSymbolicLink()) {
          skipped++
          continue
        }
        const item = new UploadNode(name, path, stat, parent)
        if (stat.isDirectory()) dirs.push(item)
        else {
          total += stat.size
          if (!Number.isSafeInteger(total)) throw new Error('tree')
          files.push(item)
        }
      }
      await parent.checkPath(guard)
    }
    this.directories = dirs
    this.files = files
    this.skipped = skipped
    this.total = total
    this.scanned = true
  }
}
