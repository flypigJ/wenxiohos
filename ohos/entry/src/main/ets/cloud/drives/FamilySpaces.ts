// Each adapter owns a registry scoped to its authenticated lifetime. The
// account's directory response, not a user-supplied string, issues a family ID.
import { DriveFile } from '../Files'

export interface FamilyRoot {
  id: string
  name: string
}

export interface FamilyEntry {
  family: string
  space: string
  id: string
  folder: boolean
  path: string
}

const revokedFamily = '家庭空间已变化，请重新选择空间'
const lockedSpace = '家庭空间仅支持浏览和下载'

export class FamilySpaces {
  private platform: string
  private records: Map<string, FamilyEntry> = new Map()
  private generation: number = 0

  constructor(platform: string) { this.platform = platform }

  begin(): number {
    this.generation++
    return this.generation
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
      spaces.push({ id, spaceId: id, space: true, name, folder: true, bytes: 0, download: '', readOnly: true })
    }
    const next = new Map<string, FamilyEntry>()
    this.records.forEach((entry: FamilyEntry, key: string) => {
      if (active.has(entry.space)) next.set(key, entry)
    })
    for (const root of roots) {
      const id = '@' + this.platform + ':' + root.id
      if (!next.has(id)) next.set(id, { space: id, family: root.id, id: '', folder: true, path: '' })
    }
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
    if (!entry || entry.folder !== folder || (item && (item.spaceId !== entry.space || item.folder !== folder))) {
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

  children(files: DriveFile[], parent?: FamilyEntry, path: string = ''): DriveFile[] {
    if (parent && !this.records.has(parent.space)) throw new Error(revokedFamily)
    for (const file of files) this.raw(file.id)
    for (const file of files) {
      file.spaceId = parent?.space ?? '0'
      if (parent) {
        const id = parent.space + (file.folder ? ':d:' : ':f:') + file.id
        this.records.set(id, { space: parent.space, family: parent.family, id: file.id, folder: file.folder, path })
        file.id = id
        file.readOnly = true
      }
    }
    return files
  }
}
