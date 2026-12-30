// AGPL-3.0-only. Web-session command flow from lib/data/providers/c139.dart.
import { Link } from '../../core/Links'
import { AccountStore, CopyBinding } from '../AccountStore'
import { publicAllowed, restoreAllowed } from '../ContentLinks'
import { DriveFile } from '../Files'
import { Fields, Json, Listing, Login, dataRows, field, record, thumbnail } from '../drives/Protocol'
import { mobileAccount, mobileCommandHeaders, mobileLoginExpired } from '../drives/Mobile'

type MobileRead = (method: string, params: Json) => Promise<Json>
const INVALID = '移动口令文件列表不完整，请刷新重试'
const CHANGED = '登录状态已变更，请重新打开分享'

function commandValue(link: Link): string {
  const match = /^https:\/\/yun\.139\.com\/shareweb\/\?linkCode=([^&#\s]{1,1536})$/.exec(link.url)
  if (link.platform !== 'c139' || !match || link.code && !/^[a-zA-Z0-9]{4,8}$/.test(link.code)) {
    throw new Error('请核对移动云盘口令或提取码')
  }
  let value = ''
  try { value = decodeURIComponent(match[1].replace(/\+/g, ' ')) } catch {}
  if (!value.trim() || value.length > 128 || /[\x00-\x1f\x7f]/.test(value)) throw new Error('移动云盘口令无效')
  return value
}

function entries(raw: Object, name: string): Json[] {
  if (raw === undefined || raw === null || raw === '') return []
  if (Array.isArray(raw)) return dataRows(raw)
  const wrapper = record(raw)
  const value = wrapper[name]
  if (value === undefined && !Object.keys(wrapper).length) return []
  return Array.isArray(value) ? dataRows(value) : [record(value)]
}

function itemTime(row: Json): string {
  const raw = field(row, ['udTime', 'ctTime'])
  return raw.replace(/^(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)$/, '$1-$2-$3T$4:$5:$6+08:00')
}

function count(row: Json, key: string): number | undefined {
  if (row[key] === undefined || row[key] === null || row[key] === '') return undefined
  const raw = field(row, [key])
  if (!/^\d+$/.test(raw) || !Number.isSafeInteger(Number(raw))) throw new Error(INVALID)
  return Number(raw)
}

export class MobileCommand {
  private link: Link
  private binding?: CopyBinding
  private login?: Login
  private value: string
  private canDownload: boolean = true
  private canSave: boolean = true
  id: string = ''
  pass: string

  constructor(link: Link, binding?: CopyBinding) {
    this.value = commandValue(link)
    this.link = link
    this.pass = link.code
    this.binding = binding
    if (binding && binding.platform !== 'c139') throw new Error(CHANGED)
  }

  fork(): MobileCommand {
    const child = new MobileCommand(this.link, this.binding)
    child.login = this.login
    child.id = this.id
    child.pass = this.pass
    child.canDownload = this.canDownload
    child.canSave = this.canSave
    return child
  }

  async check(): Promise<Login> {
    // Mobile uses an issued page login, not a generic API-origin cookie.
    // Keep this handle across pages so a re-login cannot silently replace it.
    const login = this.login ?? (this.binding ? AccountStore.copyLogin(this.binding, 'c139') : AccountStore.active('c139'))
    if (!login?.access || !login.cookie || login.platform !== 'c139') throw new Error('请先登录网盘')
    if (!await AccountStore.confirm(login) || !AccountStore.valid(login, this.binding)) throw new Error(CHANGED)
    this.login = login
    return login
  }

  async headers(plain: string): Promise<Fields> {
    const signed = await mobileCommandHeaders((await this.check()).access, plain)
    await this.check()
    return signed
  }

  inspect(row: Json): void {
    const code = field(row, ['resultCode', 'code'])
    if (mobileLoginExpired(code)) throw new Error('登录已过期，请重新登录')
    if (row['success'] === false || row['error'] || (code && code !== '0')) throw new Error('移动口令无法打开，请核对提取码')
    this.canDownload = this.canDownload && publicAllowed(row)
    this.canSave = this.canSave && restoreAllowed(row)
  }

  async list(folder: string, read: MobileRead): Promise<DriveFile[]> {
    const login = await this.check()
    let account = ''
    try { account = mobileAccount(login.access) } catch { throw new Error('请先登录网盘') }
    if (!this.id) {
      const lookup: Json = { 'account': account, 'linkCode': this.value,
        'linkCodeType': /^[\u4e00-\u9fa5]{9}$/.test(this.value) ? 2 : 1, 'isPasswd': 0 }
      if (this.pass) lookup['passwd'] = this.pass
      const result = await read('getOutLinkGeneral', lookup)
      const matches = dataRows(result['outLinkGeneral'])
      if (matches.length !== 1) throw new Error('移动口令未返回唯一分享详情')
      const detail = matches[0]
      this.inspect(detail)
      const id = field(detail, ['linkID', 'linkId'])
      if (!/^[A-Za-z0-9_-]{1,256}$/.test(id) || ['0', 'root', 'null', 'undefined'].includes(id) ||
        ['linkID', 'linkId'].some((key: string) => detail[key] !== undefined && field(detail, [key]) !== id)) {
        throw new Error('移动口令未返回有效分享 ID')
      }
      const pass = this.pass || field(detail, ['passwd', 'password'])
      if (pass.length > 128 || /[\x00-\x1f\x7f]/.test(pass)) throw new Error(INVALID)
      this.id = id
      this.pass = pass
    }
    const parent = folder || 'root'
    const listing = new Listing()
    const seen = new Set<string>()
    for (let begin = 1; begin <= 19801; begin += 200) {
      const query: Json = { 'account': account, 'linkID': this.id, 'pCaID': parent, 'caSrt': 0,
        'coSrt': 0, 'srtDr': 0, 'bNum': begin, 'eNum': begin + 199, 'isPasswd': 0 }
      if (this.pass) query['passwd'] = this.pass
      const page = await read('getOutLinkInfo', query)
      if (['linkID', 'linkId'].some((key: string) => page[key] !== undefined && field(page, [key]) !== this.id) ||
        (page['pCaID'] !== undefined && field(page, ['pCaID']) !== parent)) throw new Error(INVALID)
      const dirs = entries(page['caLst'], 'outLinkCaInfo')
      const files = entries(page['coLst'], 'outLinkCoInfo')
      const length = dirs.length + files.length
      const total = count(page, 'nodNum')
      if (length > 200 || page['caLst'] === undefined && page['coLst'] === undefined && total !== 0) throw new Error(INVALID)
      for (let index = 0; index < length; index++) {
        const folderRow = index < dirs.length
        const row = folderRow ? dirs[index] : files[index - dirs.length]
        const id = field(row, [folderRow ? 'caID' : 'coID'])
        const name = field(row, [folderRow ? 'caName' : 'coName'])
        const size = folderRow ? 0 : count(row, 'coSize')
        if (size === undefined || id.length > 512 || seen.has(id)) throw new Error(INVALID)
        seen.add(id)
        listing.add(id, name, folderRow, String(size), itemTime(row), thumbnail('c139', row))
        const item = listing.files[listing.files.length - 1]
        // A newly resolved command must not transfer from another share
        // just because the new directory contains an identical filename.
        item.contentRevision = this.id
        if (!restoreAllowed(row)) item.restoreBlocked = true
        if (!publicAllowed(row)) item.downloadBlocked = true
      }
      // nodNum may include descendants. A web cursor only signals another
      // numeric range, including when the current page has fewer than 200 rows.
      if (page['nextPageCursor'] !== undefined) {
        const cursor = page['nextPageCursor']
        if (page['caLst'] === undefined || page['coLst'] === undefined ||
          (count(page, 'caLength') ?? dirs.length) !== dirs.length ||
          (count(page, 'coLength') ?? files.length) !== files.length ||
          (cursor !== null && typeof cursor !== 'string')) throw new Error(INVALID)
        if (!cursor || String(cursor).trim().toLowerCase() === 'null' || !String(cursor).trim()) break
        if (!length) throw new Error(INVALID)
      } else {
        if (total !== undefined && listing.files.length > total) throw new Error(INVALID)
        if (total === undefined ? length < 200 : listing.files.length === total) break
        if (length !== 200) throw new Error(INVALID)
      }
      if (begin === 19801) throw new Error(INVALID)
    }
    for (const item of listing.files) {
      if (!this.canSave) item.restoreBlocked = true
      if (!this.canDownload) item.downloadBlocked = true
    }
    return listing.files
  }
}
