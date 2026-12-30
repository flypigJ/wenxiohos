// AGPL-3.0-only. One user-selected original per disposable directory.
// A path or a provider folder name alone never proves we created a file.
import { DriveFile } from './Files'
import { temporaryDownload } from './Capabilities'
import { RestoreRequest } from './drives/Protocol'
import { completeRestore } from './Restore'

export interface TemporaryRecord {
  id: string
  platform: string
  owner: string
  created: number
  account: string
  space: string
  base: string
  folder: string
  copy: string
  ready: boolean
}

export interface TemporaryDrive {
  list(parent: string): Promise<DriveFile[]>
  writeName(parent: string, name: string, target?: DriveFile, destinationId?: string,
    created?: (id: string) => void): Promise<void>
  verifyDestination(parent: string, destinationId: string): Promise<void>
  restore(request: RestoreRequest, destination: string): Promise<string[]>
  remove(items: DriveFile[]): Promise<void>
}

export interface TemporaryFile {
  path: DriveFile[]
  file: DriveFile
}

interface Parent {
  id: string
  path: DriveFile[]
  grant: string
}

const BASE = '文析助手临时转存'
const ambiguous = '临时文件未确认，请在网盘核对'
const changed = '账号或下载状态已变化'
const code = /^[a-f0-9]{64}$/
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

function sharedBase(platform: string): boolean {
  return ['quark', 'uc', 'baidu'].includes(platform)
}

export function temporaryReviewPath(row: TemporaryRecord): string {
  return (sharedBase(row.platform) ? BASE + '/' : '') + temporaryName(row)
}

export function temporaryConflict(error: Error): boolean {
  return error?.message === ambiguous
}

function temporaryName(row: TemporaryRecord): string {
  if (row.platform === 'baidu') return 'tr_' + row.id
  if (sharedBase(row.platform)) return 'tr_' + row.created + '_' + row.id.slice(0, 8)
  return 'AsterLink临时转存_' + row.id
}

export function validTemporary(row: TemporaryRecord): boolean {
  return !!row && typeof row === 'object' && Object.keys(row).length === 10 && typeof row.ready === 'boolean' &&
    typeof row.id === 'string' && uuid.test(row.id) && temporaryDownload(row.platform) &&
    typeof row.owner === 'string' && /^[0-9a-z_-]{1,128}$/i.test(row.owner) &&
    Number.isSafeInteger(row.created) && row.created > 0 && typeof row.account === 'string' &&
    code.test(row.account) && typeof row.folder === 'string' && code.test(row.folder) &&
    typeof row.space === 'string' && (row.platform === 'aliyun' ? code.test(row.space) : !row.space) &&
    typeof row.base === 'string' && (sharedBase(row.platform) ? code.test(row.base) : !row.base) &&
    typeof row.copy === 'string' && (!row.copy || code.test(row.copy))
}

function writable(row: DriveFile, parent: string, platform: string): boolean {
  return !!row.id && row.id !== '0' && row.id !== parent && !row.space && !row.readOnly &&
    (platform !== 'baidu' || !!row.grant && /^[1-9][0-9]{0,31}$/.test(row.grant))
}

function sameName(row: DriveFile, name: string): boolean {
  return row.name.normalize('NFC').toLowerCase() === name.normalize('NFC').toLowerCase()
}

// Folder mtimes change when a file is added. File revisions, including
// Baidu's fs_id and its path, must remain unchanged before removing a copy.
export class TemporaryDirectory {
  private drive: TemporaryDrive
  private hash: (value: string) => string
  private current: () => boolean
  private record: TemporaryRecord
  private started: boolean = false

  constructor(record: TemporaryRecord, drive: TemporaryDrive, hash: (value: string) => string, current: () => boolean) {
    this.record = record
    this.drive = drive
    this.hash = hash
    this.current = current
  }

  private check(): void {
    if (!this.current()) throw new Error(changed)
  }

  private stamp(file: DriveFile): string {
    const row = this.record
    const fields = [row.id, row.platform, row.account, file.folder ? 'folder' : 'file', file.id, file.name,
      file.spaceId ?? '', row.platform === 'baidu' ? file.grant ?? '' : '']
    if (!file.folder) fields.push(String(file.bytes), String(file.modified ?? ''), file.contentRevision ?? '', file.md5 ?? '')
    return this.hash(JSON.stringify(fields))
  }

  private async list(id: string): Promise<DriveFile[]> {
    this.check()
    const rows = await this.drive.list(id)
    this.check()
    return rows
  }

  private async verify(folder: DriveFile): Promise<void> {
    this.check()
    if (this.record.platform === 'baidu') {
      await this.drive.verifyDestination(folder.id, folder.grant ?? '')
      this.check()
    }
  }

  private async directory(parent: Parent, name: string, create: boolean, unique: boolean): Promise<DriveFile | undefined> {
    const rows = await this.list(parent.id)
    let found = rows.filter((f: DriveFile) => sameName(f, name))
    if (unique && create && found.length) throw new Error(ambiguous)
    if (!found.length && create) {
      this.check()
      let created = ''
      await this.drive.writeName(parent.id, name, undefined, parent.grant, (id: string) => {
        if (created || !id || id === '0' || id === parent.id || id === parent.grant) throw new Error(ambiguous)
        created = id
      })
      if (!created) throw new Error(ambiguous)
      // Only repeat reads, never creation.
      for (let i = 0; i < 4; i++) {
        if (i) await new Promise<void>((resolve) => setTimeout(resolve, 400))
        found = (await this.list(parent.id)).filter((f: DriveFile) => sameName(f, name))
        if (found.length) break
      }
      if (found.length !== 1 || rows.some((f: DriveFile) => f.id === found[0].id) ||
        (this.record.platform === 'baidu' ? found[0].grant : found[0].id) !== created) throw new Error(ambiguous)
    }
    if (!found.length) return undefined
    const first = found[0]
    if (found.length !== 1 || first.name !== name || !first.folder ||
      !writable(first, parent.id, this.record.platform)) throw new Error(ambiguous)
    await this.verify(first)
    return first
  }

  private async parent(create: boolean): Promise<Parent> {
    const row = this.record
    const root: Parent = { id: '0', path: [], grant: '' }
    if (row.platform === 'aliyun') {
      const spaces = (await this.list('@spaces')).filter((f: DriveFile) =>
        !!f.space && f.folder && !f.readOnly && /^[a-zA-Z0-9_-]+:root$/.test(f.id))
      const candidates = create ? spaces : spaces.filter((f: DriveFile) => this.stamp(f) === row.space)
      if (!candidates.length || (!create && candidates.length !== 1)) throw new Error(ambiguous)
      const space = candidates[0]
      if (create) row.space = this.stamp(space)
      return { id: space.id, path: [space], grant: '' }
    }
    if (!sharedBase(row.platform)) return root
    const base = await this.directory(root, BASE, create, false)
    if (!base || (!create && row.base !== this.stamp(base))) throw new Error(ambiguous)
    if (create) row.base = this.stamp(base)
    return { id: base.id, path: [base], grant: row.platform === 'baidu' ? base.grant ?? '' : '' }
  }

  async create(request: RestoreRequest, save: (entry: TemporaryRecord) => void,
    beforeRestore?: () => void): Promise<TemporaryFile> {
    const row = this.record
    const selected = request.items[0]
    if (this.started || row.ready || row.folder || row.copy || !temporaryDownload(row.platform) ||
      !uuid.test(row.id) || !row.owner || !code.test(row.account) || request.platform !== row.platform ||
      request.aliyunFast || !request.shareId || request.items.length !== 1 || !selected.id || !selected.name.trim() ||
      selected.name === '.' || selected.name === '..' || /[\/\\\x00-\x1f\x7f]/.test(selected.name) ||
      selected.folder || selected.space || selected.readOnly || selected.downloadBlocked || selected.restoreBlocked) {
      throw new Error('该文件不允许转存下载')
    }
    this.started = true
    const parent = await this.parent(true)
    const dir = await this.directory(parent, temporaryName(row), true, true)
    if (!dir || parent.path.some((p: DriveFile) => p.id === dir.id)) throw new Error(ambiguous)
    row.folder = this.stamp(dir)
    if (!validTemporary(row)) throw new Error(ambiguous)
    // The cleanup receipt must be durable before copying any content.
    save(row)
    if ((await this.list(dir.id)).length) throw new Error(ambiguous)
    if (row.platform === 'baidu') request.destinationId = dir.grant
    await this.verify(dir)
    this.check()
    beforeRestore?.()
    const ids = await this.drive.restore(request, dir.id)
    this.check()
    if (ids.length > 1 || (['quark', 'uc'].includes(row.platform) && !ids[0])) throw new Error(ambiguous)
    for (let i = 0; i < 6; i++) {
      if (i) await new Promise<void>((resolve) => setTimeout(resolve, i * 400))
      const rows = await this.list(dir.id)
      if (!rows.length) continue
      const file = rows[0]
      if (rows.length !== 1 || !writable(file, dir.id, row.platform) ||
        parent.path.some((p: DriveFile) => p.id === file.id) ||
        !completeRestore(row.platform, request.items, ids, rows) ||
        (row.platform === 'pikpak' && selected.contentRevision && file.contentRevision &&
          selected.contentRevision !== file.contentRevision) ||
        (selected.md5 && file.md5 && selected.md5 !== file.md5)) throw new Error(ambiguous)
      await this.verify(dir)
      // A successful task may omit destination IDs. A same-name entry in
      // a formerly empty folder can supply the requested original, but is
      // not proof that we may remove it. Never promote it to a receipt.
      if (ids[0]) {
        const actual = row.platform === 'baidu' ? file.grant ?? '' : file.id
        if (actual !== ids[0] || actual === selected.id) throw new Error(ambiguous)
        row.copy = this.stamp(file)
        save(row)
      } else if (selected.bytes <= 0 || selected.exactBytes === false || selected.bytes !== file.bytes ||
        file.exactBytes === false) throw new Error(ambiguous)
      if (file.downloadBlocked) throw new Error('网盘不允许下载此文件')
      return { path: parent.path.concat([dir]), file }
    }
    throw new Error(ambiguous)
  }

  // Resolve the original, account-bound directory for a user's inspection.
  // Neither a missing ID nor a same-name replacement authorizes deletion.
  async locate(): Promise<DriveFile[]> {
    const row = this.record
    if (this.started || !validTemporary(row)) throw new Error(ambiguous)
    this.started = true
    const parent = await this.parent(false)
    const dir = await this.directory(parent, temporaryName(row), false, true)
    if (!dir || row.folder !== this.stamp(dir)) throw new Error(ambiguous)
    this.check()
    return parent.path.concat([dir])
  }

  async cleanup(): Promise<void> {
    const row = this.record
    if (this.started || !validTemporary(row)) throw new Error(ambiguous)
    this.started = true
    const name = temporaryName(row)
    const parent = await this.parent(false)
    const dir = await this.directory(parent, name, false, true)
    if (!dir) return
    if (row.folder !== this.stamp(dir)) throw new Error(ambiguous)
    const rows = await this.list(dir.id)
    if (rows.length) {
      const file = rows[0]
      if (rows.length !== 1 || !row.copy || file.folder || !writable(file, dir.id, row.platform) ||
        this.stamp(file) !== row.copy) throw new Error(ambiguous)
      await this.verify(dir)
      this.check()
      await this.drive.remove([file])
    }
    // Do not recursively remove a tree, a replacement, or a directory the
    // user has started filling. Never remove the reusable parent or trash.
    const fresh = await this.directory(parent, name, false, true)
    if (!fresh) return
    if (this.stamp(fresh) !== row.folder || (await this.list(fresh.id)).length) throw new Error(ambiguous)
    await this.verify(fresh)
    this.check()
    await this.drive.remove([fresh])
    if (await this.directory(parent, name, false, true)) throw new Error(ambiguous)
  }
}
