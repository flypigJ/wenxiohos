// Each adapter owns a registry scoped to its authenticated lifetime. The
// account's directory response, not a user-supplied string, issues a family ID.
import { DriveFile } from '../Files'

export interface FamilyRoot {
  id: string
  name: string
  downloadBlocked?: boolean
}

export interface FamilyEntry {
  family: string
  space: string
  id: string
  folder: boolean
  path: string
  key: string
  parent?: string
  blocked: boolean
  members?: Set<string>
  reading?: number
  revision?: string
  name?: string
  bytes?: number
  modified?: number
}

const revokedFamily = '家庭空间已变化，请重新选择空间'
const lockedSpace = '家庭空间仅支持浏览和下载'

// An empty listing has no row to carry the denial. The copy reader must
// still distinguish this page from an authorized empty directory.
const deniedFamilyPages = new WeakSet<DriveFile[]>()
export function familyPageDenied(rows: DriveFile[]): boolean { return deniedFamilyPages.has(rows) }

// A local generation, never a provider ticket. The same household and
// file IDs may be reissued after access was revoked.
let nextFamilyRevision = 0

export class FamilySpaces {
  private platform: string
  private records: Map<string, FamilyEntry> = new Map()
  private generation: number = 0

  constructor(platform: string) { this.platform = platform }

  begin(): number {
    this.generation++
    return this.generation
  }

  beginListing(parent?: FamilyEntry): number {
    if (!parent) return 0
    if (this.records.get(parent.key) !== parent) throw new Error(revokedFamily)
    parent.reading = (parent.reading ?? 0) + 1
    return parent.reading
  }

  publish(version: number, roots: FamilyRoot[]): DriveFile[] {
    if (version !== this.generation) throw new Error(revokedFamily)
    const active = new Set<string>()
    const spaces: DriveFile[] = [
      { id: '0', spaceId: '0', space: true, name: '个人空间', folder: true, bytes: 0, download: '' }
    ]
    for (const root of roots) {
      const id = '@' + this.platform + ':' + root.id
      if (root.id === '0' || !/^[a-zA-Z0-9_-]{1,128}$/.test(root.id) || active.has(id)) {
        throw new Error('家庭空间编号无效或重复')
      }
      active.add(id)
      const name = root.name.trim().replace(/[\/\\\x00-\x1f\x7f]/g, ' ').trim().slice(0, 128) || '家庭云'
      const space: DriveFile = { id, spaceId: id, space: true, name, folder: true, bytes: 0, download: '', readOnly: true }
      if (root.downloadBlocked) space.downloadBlocked = true
      spaces.push(space)
    }
    const next = new Map<string, FamilyEntry>()
    for (const root of roots) {
      const id = '@' + this.platform + ':' + root.id
      const blocked = !!root.downloadBlocked
      const previous = this.records.get(id)
      if (previous && previous.blocked === blocked) next.set(id, previous)
      else next.set(id, { space: id, family: root.id, id: '', folder: true, path: '', key: id, blocked })
    }
    this.records.forEach((entry: FamilyEntry, key: string) => {
      if (entry.parent && active.has(entry.space) && next.get(entry.space) === this.records.get(entry.space)) {
        next.set(key, entry)
      }
    })
    this.records = next
    return spaces
  }

  private raw(id: string): void {
    if (!id || id.length > 512 || id.startsWith('@') || /[\/\\\x00-\x1f\x7f]/.test(id)) throw new Error(revokedFamily)
  }

  // An unknown scoped key cannot fall back to the personal drive.
  locate(id: string, folder: boolean, item?: DriveFile): FamilyEntry | undefined {
    if (!id.startsWith('@')) {
      this.raw(id)
      if (item && (item.space || item.readOnly || item.folder !== folder || item.spaceId && item.spaceId !== '0')) {
        throw new Error(revokedFamily)
      }
      return undefined
    }
    const entry = this.records.get(id)
    if (!entry || entry.folder !== folder || (item && (item.spaceId !== entry.space || item.folder !== folder ||
      !folder && (entry.blocked || item.downloadBlocked || entry.revision && item.grant !== entry.revision)))) {
      throw new Error(revokedFamily)
    }
    return entry
  }

  writable(items: DriveFile[], destination?: string): void {
    if (destination !== undefined) {
      if (destination.startsWith('@')) throw new Error(lockedSpace)
      this.raw(destination)
    }
    for (const item of items) {
      if (item.id.startsWith('@') || item.readOnly || item.space || item.id === '0' || item.spaceId && item.spaceId !== '0') {
        throw new Error(lockedSpace)
      }
      this.raw(item.id)
    }
  }

  // Retire all issued descendant IDs without disabling browsing of a
  // newly restricted directory. Keep unrelated branches and spaces live.
  private revoke(key: string): void {
    const pending = [key]
    while (pending.length) {
      const id = pending.pop()!
      const entry = this.records.get(id)
      if (!entry) continue
      this.records.delete(id)
      entry.members?.forEach((child: string) => {
        if (this.records.get(child)?.parent === id) pending.push(child)
      })
    }
  }

  children(files: DriveFile[], parent?: FamilyEntry, path: string = '', denied: boolean = false,
    reading: number = 0): DriveFile[] {
    if (parent && (this.records.get(parent.key) !== parent ||
      reading && parent.reading !== reading)) throw new Error(revokedFamily)
    // Validate the complete page before updating any entry. A malformed
    // directory cycle must not replace an ancestor while it is being read.
    const ancestors = new Set<string>()
    let step = parent
    while (step) {
      if (ancestors.has(step.id)) throw new Error(revokedFamily)
      ancestors.add(step.id)
      step = step.parent ? this.records.get(step.parent) : undefined
    }
    const members = new Set<string>()
    for (const file of files) {
      this.raw(file.id)
      if (!parent) continue
      const id = parent.space + (file.folder ? ':d:' : ':f:') + file.id
      if (members.has(id) || file.folder && ancestors.has(file.id)) throw new Error(revokedFamily)
      members.add(id)
    }
    const blocked = !!parent && (parent.blocked || denied)
    if (blocked && !files.length) deniedFamilyPages.add(files)
    for (const file of files) {
      file.spaceId = parent?.space ?? '0'
      if (parent) {
        const id = parent.space + (file.folder ? ':d:' : ':f:') + file.id
        if (blocked) file.downloadBlocked = true
        let entry = this.records.get(id)
        if (entry && (entry.parent !== parent.key || entry.path !== path || entry.blocked !== !!file.downloadBlocked ||
          entry.name !== file.name || entry.modified !== file.modified || !file.folder && entry.bytes !== file.bytes)) {
          this.revoke(id)
          entry = undefined
        }
        if (!entry) {
          entry = { space: parent.space, family: parent.family, id: file.id, folder: file.folder, path,
            key: id, parent: parent.key, blocked: !!file.downloadBlocked,
            name: file.name, bytes: file.bytes, modified: file.modified }
          if (!entry.blocked && !file.folder && this.platform !== 'wopan') entry.revision = 'family:' + (++nextFamilyRevision)
          this.records.set(id, entry)
        }
        if (entry.revision) file.grant = entry.revision
        file.id = id
        file.readOnly = true
      }
    }
    if (parent) {
      parent.members?.forEach((id: string) => {
        if (!members.has(id) && this.records.get(id)?.parent === parent.key) this.revoke(id)
      })
      parent.members = members
    }
    return files
  }
}
