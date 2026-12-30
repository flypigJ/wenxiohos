// AGPL-3.0-only. The scan and every path recheck are read-only. Only the
// upload task owns the destination IDs and decides when a write is safe.
import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { AccountStore, CopyBinding } from '../AccountStore'
import { personalDownload } from '../Capabilities'
import { DriveLogin } from '../DriveLogin'
import { DriveFile, contentMd5, copyEntryKey } from '../Files'
import { familyPageDenied } from '../drives/FamilySpaces'
import { Personal } from '../Personal'
import { validName, validParent } from '../uploads/UploadFile'
import { WifiAccess } from '../../transfers/WifiAccess'
import { CopyNode, CopyOrigin, CopyPlan, CopySource } from './CopySource'
import { copyRateLimited, copySelection, familyCopyPath, familySnapshot, recheckFamilyPath } from './CopyPolicy'
import { DriveCopy } from './DriveCopy'
import { ShareOrigin, ShareReader, shareIdentity } from './ShareOrigin'

const MAX_DEPTH = 40
const MAX_FILES = 3000
const MAX_DIRECTORIES = 10000

// A new scope is created for each attempt. An old, late login cannot install
// its reader in a newer attempt, even for the same account.
class TreeReader {
  private readonly platform: string
  private readonly current: () => boolean
  private readonly target?: CopyBinding
  private readonly share?: ShareOrigin
  private sharedReader?: ShareReader
  private drive?: Personal
  private pin?: Promise<boolean>
  private bound: boolean = false
  private reason?: Error
  private abort?: () => void

  private verified: boolean = false

  constructor(platform: string, current: () => boolean, target?: CopyBinding, share?: ShareOrigin) {
    this.target = target
    this.share = share
    this.platform = platform
    this.current = current
  }

  checkNetwork(): void {
    if (this.bound && !WifiAccess.valid()) throw new Error('copy-wifi')
  }

  guard(check: () => void): void {
    if (this.reason) throw this.reason
    check()
    if (!this.current()) throw new Error('account')
    this.checkNetwork()
  }

  stop(error: Error): void {
    if (this.reason) return
    this.reason = error
    this.abort?.()
    try { this.sharedReader?.close() } catch {}
    this.sharedReader = undefined
    try { this.drive?.close() } catch {}
    this.drive = undefined
  }

  private async network<T>(pending: Promise<T>, check: () => void): Promise<T> {
    const until = Date.now() + 90000
    const timer = setInterval(() => {
      try {
        this.guard(check)
        if (Date.now() > until) throw new Error('copy-network')
      } catch (error) { this.stop(error as Error) }
    }, 500)
    let result: T
    try {
      result = await new Promise<T>((resolve, reject) => {
        this.abort = () => reject(this.reason)
        pending.then(resolve, reject)
      })
    } catch (error) {
      this.guard(check)
      const err = error as Error
      if (copyRateLimited(err.message)) throw new Error('rate-limit')
      if (['copy-login', 'copy-denied', 'copy-changed', 'copy-reply', 'copy-save-first', 'copy-network', 'copy-wifi',
        'account', 'stopped', 'tree'].includes(err.message)) throw err
      if (DriveLogin.expired(err) || /登录|账号|身份验证/.test(err.message)) throw new Error('account')
      if (/变化|不存在|已删除|已移除/.test(err.message)) throw new Error('copy-changed')
      if (/目录过大|过多/.test(err.message)) throw new Error('tree')
      if (/权限|不支持|无效|不完整|目录异常/.test(err.message)) throw new Error('copy-reply')
      throw new Error('copy-network')
    } finally {
      clearInterval(timer)
      this.abort = undefined
    }
    this.guard(check)
    return result
  }

  async start(wifi: boolean, check: () => void, workspace?: string): Promise<void> {
    this.guard(check)
    if (this.drive || this.sharedReader) return
    if (wifi) {
      this.pin = WifiAccess.acquire()
      try { this.bound = await this.pin } catch { throw new Error('copy-wifi') }
      this.guard(check)
      if (!this.bound) throw new Error('copy-wifi')
    }
    if (this.share) {
      this.sharedReader = this.share.open(() => this.guard(check))
      return
    }
    const drive = await this.network(DriveLogin.open(this.platform).then((opened: Personal | undefined) => {
      if (this.reason) {
        opened?.close()
        throw this.reason
      }
      this.drive = opened
      return opened
    }), check)
    this.guard(check)
    if (!drive) throw new Error('account')
    if (this.platform === 'ctfile' && (this.target || workspace !== undefined)) {
      if (!workspace || !/^[1-9]\d{0,31}$/.test(workspace)) throw new Error('copy-changed')
      await this.network(drive.connect(false, workspace), check)
      if (drive.readWorkspace() !== workspace) throw new Error('copy-changed')
    } else await this.network(drive.connect(), check)
  }

  async checkFamily(path: DriveFile[], check: () => void): Promise<void> {
    this.guard(check)
    if (!this.drive || this.share || this.abort) throw new Error('stopped')
    if (this.platform !== 'c139') {
      const subject = await this.network(this.drive.identify(), check)
      if (!subject || subject !== AccountStore.active(this.platform)?.subject) throw new Error('account')
    }
    await recheckFamilyPath(this.platform, path, (id: string) => this.list(id, check))
    this.guard(check)
  }

  async list(id: string, check: () => void, relative: DriveFile[] = []): Promise<DriveFile[]> {
    this.guard(check)
    if (this.sharedReader && !this.abort) return this.network(this.sharedReader.list(relative), check)
    if (!this.drive || this.abort) throw new Error('stopped')
    const rows = await this.network(this.drive.list(id), check)
    if (!Array.isArray(rows)) throw new Error('copy-reply')
    if (id.startsWith('@') && familyPageDenied(rows)) throw new Error('copy-denied')
    if (!this.verified && this.target && this.target.platform === this.platform) {
      const subject = await this.network(this.drive.identify(), check)
      if (!AccountStore.verifyCopy(this.target, subject, true)) throw new Error('account')
      this.verified = true
    }
    return rows
  }

  async dispose(): Promise<void> {
    this.stop(new Error('stopped'))
    if (this.pin) {
      try { await this.pin } catch {}
    }
    if (this.bound) {
      this.bound = false
      await WifiAccess.release().catch(() => {})
    }
  }
}

class SourceFolder {
  readonly row: DriveFile
  readonly parent?: SourceFolder
  readonly depth: number
  readonly node: CopyNode
  readonly children: Map<string, DriveFile> = new Map()

  constructor(row: DriveFile, parent: SourceFolder | undefined,
    verify: (folder: SourceFolder, check: () => void) => Promise<void>) {
    this.row = row
    this.parent = parent
    this.depth = parent ? parent.depth + 1 : 0
    this.node = { name: row.name, parent: parent?.node, identity: '', remote: '', directory: row,
      verify: (check: () => void): Promise<void> => verify(this, check) }
  }
}

interface TreeSnapshot {
  folders: SourceFolder[]
  plan: CopyPlan
}

function relativePath(folder?: SourceFolder): DriveFile[] {
  const path: DriveFile[] = []
  let current = folder
  while (current) {
    path.push(current.row)
    current = current.parent
  }
  return path.reverse()
}

export class CopyTree implements CopySource {
  readonly name: string
  readonly bytes: number = 0
  readonly folder: boolean = true
  private readonly context: common.UIAbilityContext
  private readonly platform: string
  private readonly parent: string
  private readonly root: DriveFile
  private readonly wifi: boolean
  private readonly owner: string
  private readonly current: () => boolean
  private readonly target?: CopyBinding
  private readonly requested: () => boolean
  private readonly share?: ShareOrigin
  private readonly family?: DriveFile[]
  private snapshot?: TreeSnapshot
  private reader?: TreeReader
  private measuring?: DriveCopy
  private busy: boolean = false
  private cleanup?: Promise<void>

  constructor(context: common.UIAbilityContext, platform: string, parent: string, file: DriveFile,
    wifi: boolean, valid: () => boolean, target?: CopyBinding, share?: ShareOrigin, familyPath?: DriveFile[]) {
    if (familyPath) {
      if (!file.folder || share || !target?.ownerId || target.platform === platform ||
        !familyCopyPath(platform, familyPath) || familyPath[familyPath.length - 1].id !== parent ||
        !copySelection(file, platform, familyPath)) throw new Error('copy-denied')
      this.family = familySnapshot(familyPath)
    }
    this.target = target
    this.share = share
    this.context = context
    this.platform = platform
    this.parent = parent
    this.name = file.name
    this.root = this.identity(file)
    this.wifi = wifi
    this.owner = AccountStore.ownerId(platform)
    this.current = AccountStore.watching(platform)
    this.requested = valid
  }

  get manualResume(): boolean { return !!this.family }

  valid(): boolean {
    try {
      if (this.family && (this.target?.platform === this.platform ||
        this.platform !== 'c139' && !AccountStore.canRelogin(this.platform, this.owner))) return false
      return (this.share ? this.share.valid() : !!this.owner) && this.current() && this.requested() && (!this.target || this.target.valid()) &&
        this.owner === AccountStore.ownerId(this.platform)
    } catch { return false }
  }

  origin(): CopyOrigin | undefined {
    if (this.share || this.family || !this.target || !this.owner) return undefined
    return { platform: this.platform, ownerId: this.owner, parent: this.parent, wifi: this.wifi, item: this.root }
  }

  checkNetwork(): void { this.reader?.checkNetwork() }
  cancel(): void {
    this.reader?.stop(new Error('stopped'))
    this.measuring?.cancel()
  }

  async prepare(): Promise<fs.File | undefined> { throw new Error('copy-reply') }

  async dispose(): Promise<void> {
    if (this.cleanup) return this.cleanup
    const reader = this.reader
    if (!reader) return
    this.reader = undefined
    this.cleanup = reader.dispose()
    try { await this.cleanup } finally { this.cleanup = undefined }
  }

  // Baidu's fs_id is stable even though its row key is a reusable path.
  // Other grants, download links and preview addresses never enter the plan.
  private identity(row: DriveFile): DriveFile {
    if (this.share) return shareIdentity(row, this.platform)
    return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, download: '',
      exactBytes: row.exactBytes, space: row.space, spaceId: row.spaceId, readOnly: row.readOnly,
      downloadBlocked: row.downloadBlocked, modified: row.modified, md5: contentMd5(row.md5 ?? ''),
      grant: this.platform === 'baidu' ? row.grant : undefined,
      contentRevision: this.platform === 'wopan' || this.platform === 'pikpak' ? row.contentRevision : undefined }
  }

  private ancestors(parent?: SourceFolder): DriveFile[] {
    if (this.family) return this.family.concat(relativePath(parent))
    return this.share ? relativePath(parent) : []
  }

  private validate(row: DriveFile, parent: string, path: DriveFile[]): void {
    if (this.family) {
      if (!row || !path.length || path[path.length - 1].id !== parent ||
        !copySelection(row, this.platform, path)) throw new Error('copy-denied')
      return
    }
    if (this.share) {
      this.share.validate(row)
      if (row.folder && this.share.path.some((step: DriveFile) => step.id === row.id)) throw new Error('tree')
      return
    }
    if (!row || typeof row.folder !== 'boolean' || typeof row.id !== 'string' || row.id === '0' ||
      row.spaceId !== this.root.spaceId || row.spaceId?.startsWith('@')) throw new Error('copy-reply')
    if (typeof row.name !== 'string' || !validName(row.name)) throw new Error('name')
    if (!copySelection(row, this.platform)) {
      if (!row.folder && row.bytes === 0 && row.exactBytes !== false) throw new Error('empty')
      throw new Error('copy-reply')
    }
    if (this.platform === 'baidu' && (typeof row.grant !== 'string' || !/^[1-9]\d{0,31}$/.test(row.grant) ||
      row.id !== (parent === '0' || parent === '/' ? '/' : parent + '/') + row.name)) throw new Error('copy-reply')
    if (row.folder) {
      if (!validParent(this.platform, row.id) || !Number.isSafeInteger(row.bytes) || row.bytes < 0) {
        throw new Error('copy-reply')
      }
    } else {
      if (this.platform === 'wopan' && !row.contentRevision ||
        this.platform === 'pan115' && (!/^\d{1,32}$/.test(row.id) || !/^[A-Za-z0-9]{1,256}$/.test(row.grant ?? ''))) {
        throw new Error('copy-reply')
      }
    }
  }

  private compare(previous: DriveFile, row: DriveFile, parent: string, path: DriveFile[]): void {
    if (this.share) {
      this.share.compare(previous, row)
      return
    }
    try { this.validate(row, parent, path) } catch { throw new Error('copy-changed') }
    if (previous.id !== row.id || previous.name !== row.name || previous.folder !== row.folder ||
      previous.modified !== row.modified || previous.spaceId !== row.spaceId ||
      this.platform === 'baidu' && previous.grant !== row.grant || !row.folder &&
      (previous.bytes !== row.bytes || previous.exactBytes !== row.exactBytes ||
       previous.md5 !== contentMd5(row.md5 ?? '') ||
       (this.platform === 'wopan' || this.platform === 'pikpak') &&
       previous.contentRevision !== row.contentRevision)) throw new Error('copy-changed')
  }

  private async locate(reader: TreeReader, parentFolder: SourceFolder | undefined, row: DriveFile, check: () => void): Promise<void> {
    const parent = parentFolder?.row.id ?? this.parent
    const path = this.ancestors(parentFolder)
    const items = await reader.list(parent, check, path)
    const key = copyEntryKey(this.platform, row)
    const matches = items.filter((item: DriveFile) => !!item && copyEntryKey(this.platform, item) === key)
    if (matches.length !== 1) throw new Error('copy-changed')
    this.compare(row, matches[0], parent, path)
  }

  private async members(reader: TreeReader, folder: SourceFolder, check: () => void): Promise<void> {
    const path = this.ancestors(folder)
    const rows = await reader.list(folder.row.id, check, path)
    if (rows.length !== folder.children.size) throw new Error('copy-changed')
    const seen = new Set<string>()
    for (const row of rows) {
      if (!row) throw new Error('copy-changed')
      const key = copyEntryKey(this.platform, row)
      const original = folder.children.get(key)
      if (!original || seen.has(key)) throw new Error('copy-changed')
      this.compare(original, row, folder.row.id, path)
      seen.add(key)
    }
  }

  private async verify(folder: SourceFolder, directory: boolean, check: () => void): Promise<void> {
    const reader = this.reader
    if (!reader || this.busy || !this.snapshot) throw new Error('stopped')
    this.busy = true
    try {
      if (this.share) {
        // Listing a public path already revalidates its entire ancestry.
        if (directory) await this.members(reader, folder, check)
        else await this.locate(reader, folder.parent, folder.row, check)
        reader.guard(check)
        return
      }
      // Even an empty directory can trigger a destination write. Reopen
      // membership before walking from the selected root to that directory.
      if (this.family) await reader.checkFamily(this.family, check)
      const path: SourceFolder[] = []
      let step: SourceFolder | undefined = folder
      while (step) {
        path.push(step)
        step = step.parent
      }
      for (let i = path.length - 1; i >= 0; i--) {
        await this.locate(reader, path[i].parent, path[i].row, check)
      }
      if (directory) await this.members(reader, folder, check)
      reader.guard(check)
    } finally { this.busy = false }
  }

  private async discover(reader: TreeReader, check: () => void): Promise<TreeSnapshot> {
    const verify = (folder: SourceFolder, guard: () => void): Promise<void> => this.verify(folder, true, guard)
    const folders = [new SourceFolder(this.root, undefined, verify)]
    const visited = new Set<string>([this.parent, this.root.id])
    for (const dir of this.family ?? []) visited.add(dir.id)
    const baiduIds = new Set<string>([this.root.grant ?? ''])
    const files: CopyNode[] = []
    const pending: DriveCopy[] = []
    let total = 0
    for (let i = 0; i < folders.length; i++) {
      const parent = folders[i]
      const path = this.ancestors(parent)
      const rows = await reader.list(parent.row.id, check, path)
      if (rows.length > MAX_DIRECTORIES + MAX_FILES - folders.length - files.length) throw new Error('tree')
      const names = new Set<string>()
      for (const row of rows) {
        if (parent.depth + 1 >= MAX_DEPTH) throw new Error('tree')
        this.validate(row, parent.row.id, path)
        if (this.platform === 'baidu' && row.grant) {
          if (baiduIds.has(row.grant)) throw new Error('copy-changed')
          baiduIds.add(row.grant)
        }
        const name = row.name.normalize('NFC').toLowerCase()
        if (names.has(name)) throw new Error('duplicate')
        const key = copyEntryKey(this.platform, row)
        if (parent.children.has(key)) throw new Error('copy-changed')
        names.add(name)
        const stable = this.identity(row)
        parent.children.set(key, stable)
        if (row.folder) {
          if (folders.length >= MAX_DIRECTORIES || visited.has(row.id)) throw new Error('tree')
          visited.add(row.id)
          folders.push(new SourceFolder(stable, parent, verify))
        } else {
          if (files.length >= MAX_FILES) throw new Error('tree')
          if (this.family) {
            if (visited.has(row.id)) throw new Error('copy-changed')
            visited.add(row.id)
          }
          this.share?.checkRoute(row)
          const child = this.share?.child(path, stable)
          // Family grants are transient. Pass the fresh row to the reader
          // only. The snapshot stores its scoped ID and content revision.
          const source = new DriveCopy(this.context, this.platform, parent.row.id, this.family ? row : child?.selected ?? stable,
            this.wifi, () => this.valid(), this.target, child, this.family ? path : undefined)
          if (source.pendingLength) pending.push(source)
          total += source.bytes
          if (!Number.isSafeInteger(total)) throw new Error('tree')
          files.push({ name: row.name, parent: parent.node, identity: '', remote: '', source,
            verify: (guard: () => void): Promise<void> => this.verify(parent, false, guard) })
        }
      }
    }
    // Reject inaccessible entries and duplicate names across the tree
    // before spending even a one-byte request on a rounded file length.
    for (const source of pending) {
      reader.guard(check)
      this.measuring = source
      try { await source.measure(() => reader.guard(check)) }
      finally { this.measuring = undefined }
      reader.guard(check)
      total += source.bytes
      if (!Number.isSafeInteger(total)) throw new Error('tree')
    }
    const directories = folders.map((item: SourceFolder) => item.node)
    return { folders, plan: { directories, files, total } }
  }

  async scan(check: () => void): Promise<CopyPlan> {
    if (this.busy || this.cleanup) throw new Error('stopped')
    this.busy = true
    const reader = this.reader ?? new TreeReader(this.platform, () => this.valid(), this.target, this.share)
    this.reader = reader
    try {
      reader.guard(check)
      if ((!this.share && !this.family && (!personalDownload(this.platform) || !validParent(this.platform, this.parent))) ||
        !this.root.folder || this.root.id === this.parent) throw new Error('copy-reply')
      this.validate(this.root, this.parent, this.family ?? [])
      await reader.start(this.wifi, check, this.root.spaceId)
      if (this.family) await reader.checkFamily(this.family, check)
      await this.locate(reader, undefined, this.root, check)
      if (this.snapshot) {
        // Match by source identity, independent of list order. Never replace
        // a partially completed destination plan with a newly scanned tree.
        for (const folder of this.snapshot.folders) await this.members(reader, folder, check)
        reader.guard(check)
        return this.snapshot.plan
      }
      const scanned = await this.discover(reader, check)
      reader.guard(check)
      this.snapshot = scanned
      return scanned.plan
    } catch (error) {
      await this.dispose()
      throw error as Error
    } finally { this.busy = false }
  }
}
