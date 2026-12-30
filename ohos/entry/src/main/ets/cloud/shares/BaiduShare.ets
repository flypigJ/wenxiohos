import { DriveFile, exactLength } from '../Files'
import { publicAllowed, restoreAllowed } from '../ContentLinks'
import { RestoreDetail, RestoreRequest } from '../drives/Protocol'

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
  restoreBlocked: boolean
  originals: Map<string, RestoreDetail>
  personal: Map<string, DriveFile>
  paths: Set<string>
}

interface BaiduEntry {
  page: BaiduPage
  name: string
  bytes: number
  url: string
  folder: boolean
  blocked: boolean
  fsId: string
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
      sign: '', timestamp: '', key: '', blocked: !!parent?.blocked,
      restoreBlocked: !!parent && (parent.page.restoreBlocked || !parent.page.originals.has(folder)),
      originals: new Map<string, RestoreDetail>(), personal: new Map<string, DriveFile>(), paths: new Set<string>() }
  }

  static restrictRestore(page: BaiduPage, row: BaiduRow): void {
    if (!restoreAllowed(row)) page.restoreBlocked = true
  }

  // Keep personal paths private. Download eligibility is independent of the
  // permission to copy this share to another folder.
  capture(page: BaiduPage, file: DriveFile, raw: BaiduRow): void {
    const fsId = String(raw['fs_id'] ?? '')
    const path = typeof raw['path'] === 'string' ? raw['path'] as string : ''
    if (path) {
      BaiduShare.checkPath(page.folder, path, file.name)
      if (page.paths.has(path)) throw new Error(baiduChanged)
      page.paths.add(path)
    }
    if (file.folder ? path !== file.id : fsId !== file.id) throw new Error(baiduChanged)
    if (!file.folder && path && /^[1-9]\d{0,31}$/.test(fsId) && (raw['isdir'] === 0 || raw['isdir'] === '0') &&
      (raw['dlink'] === undefined || raw['dlink'] === '') && exactLength(raw['size']) === file.bytes && publicAllowed(raw)) {
      page.personal.set(fsId, { id: path, grant: fsId, name: file.name, folder: false, bytes: file.bytes,
        modified: file.modified, download: '' })
    }
    if (restoreAllowed(raw)) page.originals.set(file.id, { id: file.id, fsId, path })
  }

  restore(request: RestoreRequest): void {
    const folder = request.parent || '/'
    if (request.platform !== 'baidu' || !request.items.length || request.items.length > 100 ||
      request.ancestors.length > 64 || (request.ancestors.length ?
        request.ancestors[request.ancestors.length - 1] : '/') !== folder) throw new Error(baiduChanged)
    let previous = '/'
    for (const id of request.ancestors) {
      const dir = this.entries.get(id)
      if (!dir?.folder || dir.page.folder !== previous || dir.page.restoreBlocked ||
        !dir.page.originals.has(id)) throw new Error(baiduChanged)
      previous = id
    }
    const seen = new Set<string>()
    const details: RestoreDetail[] = []
    let grant: BaiduPage | undefined
    for (const file of request.items) {
      const entry = this.entries.get(file.id)
      if (!entry || entry.page.folder !== folder || (grant && entry.page !== grant) ||
        entry.name !== file.name || entry.bytes !== file.bytes || entry.folder !== file.folder ||
        (file.folder && entry.fsId !== file.grant)) throw new Error(baiduChanged)
      grant = entry.page
      const detail = grant.originals.get(file.id)
      if (grant.restoreBlocked || !detail) throw new Error('该分享不允许转存')
      const fsId = detail.fsId ?? ''
      if (!/^[1-9]\d{0,31}$/.test(fsId) || fsId !== entry.fsId || seen.has(fsId)) throw new Error(baiduChanged)
      seen.add(fsId)
      details.push({ id: file.id, fsId, path: detail.path })
    }
    if (!grant || !/^[1-9]\d{0,31}$/.test(grant.owner) || !/^[1-9]\d{0,31}$/.test(grant.shareId) ||
      (request.code && !grant.key)) throw new Error(baiduChanged)
    request.owner = grant.owner
    request.shareId = grant.shareId
    request.token = grant.key
    request.details = details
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
      if (page.restoreBlocked || !page.originals.has(file.id)) file.restoreBlocked = true
      if (page.blocked || file.downloadBlocked) {
        file.download = ''
        file.downloadBlocked = true
      }
      this.entries.set(file.id, { page, folder: file.folder, name: file.name,
        bytes: file.bytes, url: file.download, blocked: !!file.downloadBlocked,
        fsId: file.folder ? file.grant ?? '' : file.id })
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
