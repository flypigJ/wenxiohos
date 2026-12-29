import { DriveFile } from './Files'
import { ShareSession } from './ShareSession'

// An in-memory back stack belongs to a single CloudPanel. A snapshot owns its
// share grants; a restored one hands them back to the page exactly once.
export interface DirectorySnapshot {
  path: string[]
  rows: DriveFile[]
  offset: number
  session?: ShareSession
  valid: () => boolean
  createdAt: number
}

export class DirectoryTrail {
  private parents: DirectorySnapshot[] = []
  private count: number = 0

  private drop(frame: DirectorySnapshot): void {
    this.count -= frame.rows.length
    frame.session?.cancel()
  }

  clear(): void {
    for (const frame of this.parents) this.drop(frame)
    this.parents = []
  }

  remember(path: DriveFile[], rows: DriveFile[], offset: number,
    session: ShareSession | undefined, valid: () => boolean): void {
    const frame: DirectorySnapshot = { path: path.map((item: DriveFile) => item.id),
      rows: rows.slice(), offset: Math.max(0, offset), session, valid, createdAt: Date.now() }
    this.parents.push(frame)
    this.count += rows.length
    while (this.parents.length > 8 || this.count > 10000) {
      const first = this.parents.shift()
      if (first) this.drop(first)
    }
  }

  take(path: DriveFile[]): DirectorySnapshot | undefined {
    while (this.parents.length) {
      const frame = this.parents[this.parents.length - 1]
      if (frame.path.length < path.length) return undefined
      this.parents.pop()
      const age = Date.now() - frame.createdAt
      if (frame.path.length === path.length && frame.path.every((id: string, i: number) => id === path[i].id) &&
        age >= 0 && age < 90000 && frame.valid()) {
        this.count -= frame.rows.length
        return frame
      }
      this.drop(frame)
    }
    return undefined
  }
}
