import { DriveFile } from '../Files'
import { publicAllowed } from '../ContentLinks'

type BaiduRow = Record<string, Object>
const baiduChanged = '分享内容已变化，请刷新目录后重新选择'

export interface BaiduPage {
  folder: string
  owner: string
  shareId: string
  sign: string
  timestamp: string
  key: string
  blocked: boolean
}

interface BaiduEntry {
  page: BaiduPage
  name: string
  bytes: number
  url: string
  folder: boolean
  blocked: boolean
}

// Keep listing authority private to this session. A later directory request
// may issue different credentials, even if its files are in the same batch.
export class BaiduShare {
  private entries: Map<string, BaiduEntry> = new Map()

  fork(): BaiduShare {
    const copy = new BaiduShare()
    this.entries.forEach((entry: BaiduEntry, id: string) => { copy.entries.set(id, entry) })
    return copy
  }

  knows(id: string): boolean { return this.entries.get(id)?.folder === true }

  start(folder: string): BaiduPage {
    const parent = this.entries.get(folder)
    if (folder !== '/' && !parent?.folder) throw new Error(baiduChanged)
    if (folder === '/') this.entries.clear()
    else {
      this.entries.forEach((item: BaiduEntry, id: string) => {
        if (item.page.folder === folder || item.page.folder.startsWith(folder + '/')) this.entries.delete(id)
      })
    }
    return { folder, owner: parent?.page.owner ?? '', shareId: parent?.page.shareId ?? '',
      sign: '', timestamp: '', key: '', blocked: !!parent?.blocked }
  }

  static identity(page: BaiduPage, row: BaiduRow): void {
    for (const key of ['uk', 'share_id', 'shareid']) {
      if (row[key] === undefined) continue
      const incoming = String(row[key])
      const known = key === 'uk' ? page.owner : page.shareId
      if (!/^\d{1,32}$/.test(incoming) || (known && incoming !== known)) throw new Error(baiduChanged)
      if (key === 'uk') page.owner = incoming
      else page.shareId = incoming
    }
  }

  static allowed(row: BaiduRow): boolean {
    for (const name of ['errno', 'error_code']) {
      if (row[name] === undefined || String(row[name]) === '0') continue
      if (['-6', '401'].includes(String(row[name]))) throw new Error('登录已过期，请重新登录')
      throw new Error('百度未批准该请求，请核对分享权限')
    }
    if (row['success'] === false || row['state'] === false) throw new Error('百度未批准该请求，请核对分享权限')
    return publicAllowed(row)
  }

  static checkPath(folder: string, path: string, name: string): void {
    const slash = path.lastIndexOf('/')
    // A shared root may itself be nested in the owner's personal drive.
    if (!path.startsWith('/') || path.length > 512 || /[\x00-\x1f\x7f\\]/.test(path) ||
      /\/(?:\.{1,2})?(?:\/|$)/.test(path) || path.substring(slash + 1) !== name ||
      (folder !== '/' && path.substring(0, slash) !== folder)) throw new Error(baiduChanged)
  }

  finish(page: BaiduPage, files: DriveFile[]): void {
    if (files.some((f: DriveFile) => this.entries.has(f.id))) throw new Error(baiduChanged)
    for (const file of files) {
      if (page.blocked || file.downloadBlocked) {
        file.download = ''
        file.downloadBlocked = true
      }
      this.entries.set(file.id, { page, folder: file.folder, name: file.name,
        bytes: file.bytes, url: file.download, blocked: !!file.downloadBlocked })
    }
  }

  require(file: DriveFile): BaiduPage {
    const original = this.entries.get(file.id)
    if (!original || original.folder || file.folder || original.url !== file.download ||
      original.name !== file.name || original.bytes !== file.bytes) throw new Error(baiduChanged)
    if (original.blocked || file.downloadBlocked) throw new Error('该分享不允许下载')
    return original.page
  }
}
