import { Provider } from '../core/Providers'

export interface DriveGroup {
  title: string
  rows: Provider[]
}

export enum Presence {
  Active = '已登录',
  Check = '待验证',
  Off = '未登录'
}

export type DirectoryStatus = Record<string, Presence>

export function groupDrives(all: Provider[], status: DirectoryStatus, search: string): DriveGroup[] {
  const word = search.trim().toLowerCase()
  const matches = all.filter((p: Provider) => p.id !== 'github' && (p.id + p.label).toLowerCase().includes(word))
  const found: DriveGroup[] = []
  for (const title of [Presence.Active, Presence.Check, Presence.Off]) {
    const rows = matches.filter((p: Provider) => (status[p.id] ?? Presence.Off) === title)
    if (rows.length) found.push({ title, rows })
  }
  return found
}

// A fresh, successful account check outranks an earlier asynchronous scan.
// Disk storage contains just the IDs of previously connected providers.
export class DriveStatus {
  private entries: DirectoryStatus = {}
  private expires: Map<string, number> = new Map()
  private sequence: number = 0

  reset(remembered: string[] = []): void {
    this.sequence++
    this.entries = {}
    this.expires.clear()
    for (const id of remembered) this.entries[id] = Presence.Check
  }

  state(id: string, now: number = Date.now()): Presence {
    const known = this.entries[id] ?? Presence.Off
    if (known !== Presence.Active) return known
    return now < (this.expires.get(id) ?? 0) ? Presence.Active : Presence.Check
  }

  groups(all: Provider[], search: string): DriveGroup[] {
    const status: DirectoryStatus = {}
    for (const p of all) status[p.id] = this.state(p.id)
    return groupDrives(all, status, search)
  }

  update(id: string, next: Presence): void {
    this.sequence++
    this.set(id, next)
  }

  private set(id: string, next: Presence): void {
    this.entries[id] = next
    if (next === Presence.Active) this.expires.set(id, Date.now() + 15 * 60 * 1000)
    else this.expires.delete(id)
  }

  async refresh(all: Provider[], probe: (p: Provider, status: Presence) => Promise<Presence | undefined>): Promise<boolean> {
    const revision = ++this.sequence
    const checks = all.filter((p: Provider) => p.id !== 'github').map(async (p: Provider) => {
      const previous = this.state(p.id)
      try {
        const next = await probe(p, previous)
        // Only an actual, successful probe returns Active. It renews the TTL
        // even when the displayed status hasn't changed.
        if (revision === this.sequence && next !== undefined) this.set(p.id, next)
      } catch {
        if (revision === this.sequence && previous === Presence.Active) this.set(p.id, Presence.Check)
      }
    })
    await Promise.all(checks)
    return revision === this.sequence
  }
}
