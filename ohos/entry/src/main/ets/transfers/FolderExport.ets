// AGPL-3.0-only. One temporary folder grant for this explicit export.
import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { batchName, sections, TransferSection } from './Folder'
import { checkParts, ExportDirectory, FolderWriter, Payload, sameSource, selectedDirectory, UUID } from './FolderWriter'
import { Queue } from './Queue'
import { Delivery, Download, Phase } from './TransferModel'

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
      if (item.phase !== Phase.Done || item.verifiedFile && !Queue.verify(item) ||
        item.platform !== first.platform || item.owner !== first.owner ||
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
    if (rows.some((item: Download) => item.busy || item.delivery === Delivery.Pending ||
      item.delivery === Delivery.Saving)) throw new Error('export-busy')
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
