// AGPL-3.0-only. A task may reveal its destination, never grant access to it.
// Scope and path exist only while the in-memory task does. Rebuild the trail
// using the currently selected account before handing it to the browser.
import { DriveFile } from '../Files'

export interface UploadLocation {
  platform: string
  owner: string
  workspace: string
  path: DriveFile[]
  directoryIds: string[]
}

export function uploadLocation(platform: string, owner: string, resolved: string, workspace: string,
  path: DriveFile[]): UploadLocation | undefined {
  if (!owner || !resolved || path.length > 64) return undefined
  const ali = platform === 'aliyun'
  const ct = platform === 'ctfile'
  const baidu = platform === 'baidu'
  if (ali && !/^[\w-]+:[\w-]+$/.test(resolved) || ct && !/^[1-9]\d{0,31}$/.test(workspace)) return undefined
  const space = ali ? resolved.split(':')[0] + ':root' : ct ? workspace : ''
  const last = path.length ? path[path.length - 1].id : ali ? space : '0'
  if (resolved !== last && !(baidu && !path.length && resolved === '/')) return undefined
  const clean: DriveFile[] = []
  const directoryIds: string[] = []
  const seen: Set<string> = new Set()
  for (const entry of path) {
    if (!entry.folder || !entry.id || !entry.name || entry.readOnly || seen.has(entry.id) ||
      entry.space && (clean.length > 0 || ct) || space && entry.spaceId !== space) return undefined
    if (baidu) {
      if (!entry.grant || !/^[1-9]\d{0,31}$/.test(entry.grant) || directoryIds.includes(entry.grant)) return undefined
      directoryIds.push(entry.grant)
    }
    seen.add(entry.id)
    clean.push({ id: entry.id, name: entry.name, folder: true, bytes: 0, download: '',
      space: entry.space, spaceId: entry.spaceId })
  }
  if (baidu && directoryIds.length && directoryIds[directoryIds.length - 1] !== workspace) return undefined
  return { platform, owner, path: clean, workspace: space, directoryIds }
}

export async function uploadTrail(saved: UploadLocation, list: (parent: string) => Promise<DriveFile[]>,
  current: () => boolean): Promise<DriveFile[]> {
  const check = (): void => {
    if (!current()) throw new Error('账号或任务已变化，请重新选择')
  }
  const changed = '目标目录已变化，请在网盘中查看'
  const result: DriveFile[] = []
  const ali = saved.platform === 'aliyun'
  const baidu = saved.platform === 'baidu'
  check()
  let parent = saved.path[0]?.space ? '@spaces' : '0'
  if (ali && !saved.path[0]?.space) {
    const spaces = await list('@spaces')
    check()
    const roots = spaces.filter((row: DriveFile) => row.space && row.folder && row.id === saved.workspace)
    if (roots.length !== 1 || roots[0].readOnly || roots[0].spaceId !== saved.workspace) throw new Error(changed)
    result.push(roots[0])
    parent = roots[0].id
  }
  for (let i = 0; i < saved.path.length; i++) {
    const expected = saved.path[i]
    const rows = await list(parent)
    check()
    const found = rows.filter((row: DriveFile) => row.folder && row.id === expected.id)
    if (found.length !== 1) throw new Error(changed)
    const fresh = found[0]
    if (fresh.readOnly || !!fresh.space !== !!expected.space || fresh.spaceId !== expected.spaceId ||
      fresh.name !== expected.name && !(ali && fresh.space) ||
      baidu && (!fresh.grant || fresh.grant !== saved.directoryIds[i])) throw new Error(changed)
    result.push(fresh)
    parent = fresh.id
  }
  return result
}
