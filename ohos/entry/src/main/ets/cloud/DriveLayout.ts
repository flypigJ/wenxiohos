import { Provider } from '../core/Providers'

export interface DriveLayout {
  order: string[]
  hidden: string[]
}

// Only registry IDs are persisted. A newly supported drive stays visible even
// when the saved list predates it, and GitHub stays in the repository group.
export function readLayout(all: Provider[], raw: string): DriveLayout {
  const ids = all.map((p: Provider) => p.id).filter((id: string) => id !== 'github')
  const layout: DriveLayout = { order: [], hidden: [] }
  try {
    const data = JSON.parse(raw) as DriveLayout
    if (data && Array.isArray(data.order) && Array.isArray(data.hidden)) {
      for (const id of data.order) {
        if (ids.includes(id) && !layout.order.includes(id)) layout.order.push(id)
      }
      layout.hidden = ids.filter((id: string) => data.hidden.includes(id))
    }
  } catch {}
  for (const id of ids) {
    if (!layout.order.includes(id)) layout.order.push(id)
  }
  return layout
}

export function arrangedDrives(all: Provider[], layout: DriveLayout, showAll: boolean): Provider[] {
  const ordered: Provider[] = []
  for (const id of layout.order) {
    if (!showAll && layout.hidden.includes(id)) continue
    const row = all.find((p: Provider) => p.id === id)
    if (row) ordered.push(row)
  }
  return ordered
}

export function moveDrive(rows: Provider[], from: number, to: number): Provider[] {
  if (from === to || !Number.isInteger(from) || !Number.isInteger(to) ||
    Math.min(from, to) < 0 || Math.max(from, to) >= rows.length) return rows
  const result = rows.slice()
  result.splice(to, 0, result.splice(from, 1)[0])
  return result
}
