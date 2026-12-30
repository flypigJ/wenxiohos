import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hash as woHash } from '@kit.CoreFileKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { AccountStore } from '../AccountStore'
import { publicAllowed, publicContent } from '../ContentLinks'
import { DriveFile, fileType } from '../Files'
import { FamilySpaces } from './FamilySpaces'
import { woHeader, woEnvelope } from '../ShareCodec'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

const CLIENT = '1001000035'
// Web protocol parameter from WopanProtocol.webClientSecret. Only the
// api-user envelope uses it; wohome keeps its existing per-session key.
const USER_CHANNEL = 'iELf0UL07o6I8eRK'

interface WoTarget {
  id: string
  remoteId: string
  parent: string
  name: string
  bytes: number
  modified?: number
  fid: string
  revision: string
  contentRevision?: string
}

function woDigest(text: string): string {
  const digest = woHash.createHash('sha256')
  digest.update(new util.TextEncoder().encodeInto(text).buffer as ArrayBuffer)
  return digest.digest().toLowerCase()
}

function woAllowed(row: Json): boolean {
  if (!publicAllowed(row)) return false
  for (const key of ['deleted', 'isDeleted', 'forbidDownload', 'forbidden', 'restricted', 'isRestricted', 'blocked']) {
    if (row[key] !== undefined && !['false', '0'].includes(String(row[key]).toLowerCase())) return false
  }
  return (row['code'] === undefined || /^(?:0+|200)$/.test(String(row['code']))) &&
    row['success'] !== false && !row['error'] && !['denied', 'forbidden', 'blocked', 'restricted', 'failed',
    '401', '403', '429', '451'].includes(String(row['status']).toLowerCase())
}

// Authentication, file permissions and challenges share the same envelope.
// Require an explicit account-session expiry on a rejected response.
function woExpired(response: Json): boolean {
  const code = field(response, ['RSP_CODE'])
  const message = field(response, ['RSP_DESC'])
  if (!code || code === '0000' || !message || message.length > 128) return false
  const reason = message.replace(/[\s_-]+/g, '')
  return /^(?:您的?|当前|用户|账号)?(?:登录(?:状态|信息|凭证|会话)?|令牌|(?:access)?token)(?:已(?:经)?)?(?:失效|过期|无效)(?:[,，。]?请(?:您)?重新登录)?[。！!]?$/i.test(reason) ||
    /^(?:(?:invalid|expired)(?:access)?token|(?:access)?token(?:is|has)?(?:invalid|expired))[.!]?$/i.test(reason)
}

function woHeaderValue(headers: rcp.ResponseHeaders, key: string): string {
  let value = ''
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    const entry = headers[name]
    if (!entry || value || (Array.isArray(entry) && entry.length !== 1)) throw new Error('联通下载节点响应无效')
    value = (typeof entry === 'string' ? entry : entry[0]).trim()
  }
  return value
}

export class Wopan extends Adapter {
  private downloadIds: Map<string, WoTarget> = new Map()
  private listing: Map<string, number> = new Map()
  private revision: number = 0
  private namespace: string = ''
  private static salt: string = ''
  private actor: string = ''
  private probes: Set<rcp.Session> = new Set()
  private closed: boolean = false
  private family: string = ''
  private areas?: FamilySpaces

  close(): void {
    this.closed = true
    this.downloadIds.clear()
    this.listing.clear()
    this.probes.forEach((session: rcp.Session) => {
      try { session.cancel() } catch {}
    })
    super.close()
  }

  // DriveCopy opens a different adapter for the same account. Keep the
  // per-instance grant separate from this process-local content fingerprint.
  private contentRevision(parent: string, id: string, fid: string): string {
    if (!Wopan.salt) Wopan.salt = util.generateRandomUUID(true)
    if (!this.actor) this.actor = woDigest(Wopan.salt + ':' + this.login.access)
    return woDigest(JSON.stringify([this.actor, parent, id, fid]))
  }

  private spaces(): FamilySpaces {
    if (!this.areas) this.areas = new FamilySpaces('wopan')
    return this.areas
  }

  private async dispatch(key: string, params: Json): Promise<Json> {
    if (this.closed) throw new Error('已关闭联通云盘')
    const access = this.login.access
    const classify = key === 'ClassifyRule'
    const profile = key === 'AppQueryUser'
    const channel = profile ? 'api-user' : 'wohome'
    const codec = profile ? USER_CHANNEL : access
    if (profile) params['accessToken'] = access
    else if (!classify) params['clientId'] = CLIENT
    const content: Json = { 'param': await woEnvelope(JSON.stringify(params), codec, true) }
    if (profile) content['clientId'] = CLIENT
    content[classify ? 'key' : 'secret'] = true
    const request: Json = { 'header': await woHeader(key, channel), 'body': content }
    const headers: Fields = { 'Accesstoken': access, 'X-YP-Access-Token': access,
      'X-PATH': '/h5/wocloud_ai/login', 'X-CM-SERVICE': 'PHONE', 'Client-Id': CLIENT,
      'X-YP-Client-Id': CLIENT, 'clientId': CLIENT, 'source-type': 'woapi', 'X-YP-Open-Version': 'v1.0',
      'requestTime': String(Date.now()), 'Referer': 'https://panservice.mail.wo.cn/h5/wocloud_ai/login' }
    const result = await this.http.send({ method: 'POST', path: '/' + channel + '/dispatcher',
      headers, body: JSON.stringify(request) })
    const resp = record(result['RSP'])
    if (String(result['STATUS']) !== '200' || resp['RSP_CODE'] !== '0000') {
      if (woExpired(resp)) throw new Error('登录已过期，请重新登录')
      throw new Error('联通云盘未完成操作，请检查账号权限和文件状态')
    }
    const value = resp['DATA']
    if (!value) return {}
    // DriveTransport preserves numeric identifiers in plain JSON. Do the
    // same for DATA envelopes so adjacent large file IDs stay distinct.
    const decoded = typeof value === 'string' ? JSON.parse((await woEnvelope(value, codec, false))
      .replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object : value
    // The legacy download dispatcher returns DATA as an array, V2 wraps it.
    if (key === 'GetDownloadUrl' && Array.isArray(decoded)) return { 'list': decoded }
    return record(decoded)
  }

  async identify(): Promise<string> {
    const user = await this.dispatch('AppQueryUser', {})
    const value = user['userId']
    if (typeof value === 'number' && !Number.isSafeInteger(value)) return ''
    const id = field(user, ['userId'])
    if (user['success'] === false || user['error'] || !/^[a-zA-Z0-9_-]{1,128}$/.test(id) ||
      /^(?:0+|-1|null|undefined|unknown|guest|anonymous|true|false)$/i.test(id)) return ''
    return id
  }

  async capacity(): Promise<Capacity | undefined> {
    // Legacy records may have only a browser hint. Do not turn that hint
    // into an account identity or use it to request another user's quota.
    const user = this.login.subject ? (this.login.quotaUser || this.login.subject) : await this.identify()
    if (!user || user.length > 128 || /[\x00-\x20]/.test(user)) return undefined
    const result = await this.dispatch('QueryCloudUsageInfo', { 'phoneNum': user })
    const data = record(result['usageInfo'])
    return capacityOf(field(data, ['byteUsedSize']), field(data, ['byteTotalSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const spaces = this.spaces()
    if (parent === '@spaces') {
      const version = spaces.begin()
      const data = await this.dispatch('FamilyUserCurrentEncode', {})
      const home = field(data, ['defaultHomeId'])
      if (!home) throw new Error('联通云盘未返回家庭空间信息')
      const roots = spaces.publish(version, home === '0' ? [] :
        [{ id: home, name: field(data, ['defaultHomeName', 'groupName']) || '家庭云' }])
      this.family = home
      return roots
    }
    const scope = spaces.locate(parent, true)
    const listing = new Listing()
    const generation = ++this.revision
    this.listing.set(parent, generation)
    const downloads = new Map<string, string>()
    for (let page = 0; page < 200; page++) {
      const args: Json = { 'spaceType': scope ? '1' : '0', 'parentDirectoryId': scope ? scope.id || '0' : parent,
        'pageNum': page, 'pageSize': 100, 'sortRule': 1 }
      if (scope) args['familyId'] = scope.family
      const data = await this.dispatch('QueryAllFiles', args)
      if (scope && data['familyId'] && field(data, ['familyId']) !== scope.family) throw new Error('联通家庭空间已变化')
      if (this.closed || this.listing.get(parent) !== generation ||
        (data['parentDirectoryId'] !== undefined && field(data, ['parentDirectoryId']) !== args['parentDirectoryId']) ||
        (data['spaceType'] !== undefined && field(data, ['spaceType']) !== args['spaceType'])) {
        throw new Error('联通云盘目录已变化，请刷新后重试')
      }
      const rows = dataRows(data['files'])
      for (const entry of rows) {
        const id = field(entry, ['id', 'fileId'])
        const type = field(entry, ['type'])
        if (type !== '0' && type !== '1') throw new Error('联通网盘项目类型无效')
        if (scope && entry['familyId'] && field(entry, ['familyId']) !== scope.family) throw new Error('联通家庭空间已变化')
        listing.add(id, field(entry, ['name', 'fileName']), type === '0', field(entry, ['size', 'fileSize']),
          field(entry, ['createTime']), thumbnail(this.login.platform, entry))
        if (type === '1' && woAllowed(data) && woAllowed(entry) &&
          (entry['parentDirectoryId'] === undefined || field(entry, ['parentDirectoryId']) === args['parentDirectoryId']) &&
          (entry['spaceType'] === undefined || field(entry, ['spaceType']) === args['spaceType'])) {
          downloads.set(id, field(entry, ['fid']))
        }
      }
      if (rows.length < 100) {
        const files = spaces.children(listing.files, scope)
        this.listing.delete(parent)
        const live = new Set<string>()
        for (const file of files) {
          if (file.folder) continue
          const raw = spaces.locate(file.id, false, file)?.id ?? file.id
          const fid = downloads.get(raw)
          if (!fid) {
            this.downloadIds.delete(file.id)
            file.downloadBlocked = true
            continue
          }
          // An opaque revision distinguishes reused directory IDs without
          // publishing the provider's content identifier outside the adapter.
          const previous = this.downloadIds.get(file.id)
          if (previous && previous.parent === parent && previous.fid === fid && previous.name === file.name &&
            previous.bytes === file.bytes && previous.modified === file.modified) {
            file.grant = previous.revision
            if (previous.contentRevision) file.contentRevision = previous.contentRevision
          } else {
            if (!this.namespace) this.namespace = util.generateRandomUUID(true)
            file.grant = this.namespace + ':' + String(++this.revision)
            if (!scope) file.contentRevision = this.contentRevision(parent, file.id, fid)
            this.downloadIds.set(file.id, { id: file.id, remoteId: raw, parent, name: file.name, bytes: file.bytes,
              modified: file.modified, fid, revision: file.grant, contentRevision: file.contentRevision })
          }
          live.add(file.id)
        }
        this.downloadIds.forEach((entry: WoTarget, id: string) => {
          if (entry.parent === parent && !live.has(id)) this.downloadIds.delete(id)
        })
        return files
      }
    }
    throw new Error('目录过大，请分目录打开')
  }

  // The storage fid is private to this adapter and has no relation to the
  // directory-entry ID returned to the queue after final confirmation.
  matchesUpload(entry: DriveFile, parent: string, fid: string): boolean {
    const issued = this.downloadIds.get(entry.id)
    return !!issued && !this.closed && !entry.folder && !entry.readOnly && entry.spaceId === '0' &&
      !this.listing.has(parent) && issued.parent === parent && issued.revision === entry.grant &&
      issued.name === entry.name && issued.bytes === entry.bytes && issued.fid === fid
  }

  async uploadZone(parent: string): Promise<string> {
    this.spaces().writable([], parent)
    const zone = await this.dispatch('GetZoneInfo', { 'appId': '10000001' })
    if (zone['url'] !== undefined && typeof zone['url'] !== 'string') throw new Error('host')
    return field(zone, ['url'])
  }

  async uploadType(name: string): Promise<string> {
    const types = record((await this.dispatch('ClassifyRule', {}))['fileTypes'])
    const extension = fileType(name)
    const type = Object.keys(types).includes(extension) ? field(record(types[extension]), ['type']) : ''
    return /^\d{1,4}$/.test(type) ? type : '5'
  }

  async uploadFolder(parent: string, name: string): Promise<string> {
    this.spaces().writable([], parent)
    if (!this.family) this.family = field(await this.dispatch('FamilyUserCurrentEncode', {}), ['defaultHomeId'])
    if (!this.family) throw new Error('联通云盘未返回空间编号')
    const data = await this.dispatch('CreateDirectory', { 'spaceType': '0', 'familyId': this.family,
      'parentDirectoryId': parent, 'directoryName': name })
    if (!field(data, ['id']) || (data['directoryName'] && data['directoryName'] !== name) ||
      (data['parentDirectoryId'] && field(data, ['parentDirectoryId']) !== parent)) {
      throw new Error('未确认新建目录，请刷新核对')
    }
    return field(data, ['id'])
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      await this.uploadFolder(parent, name)
      return
    }
    this.spaces().writable([target], parent)
    const type = target.folder ? '0' : await this.uploadType(name)
    await this.dispatch('RenameFileOrDirectory', { 'spaceType': '0', 'type': target.folder ? 0 : 1,
      'fileType': type, 'id': target.id, 'name': name })
    this.downloadIds.delete(target.id)
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    this.spaces().writable(items, destination)
    const dirs = items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => f.id)
    const files = items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => f.id)
    if (destination && dirs.includes(destination)) throw new Error('不能移动到文件夹自身')
    if (destination) await this.dispatch('MoveFile', { 'dirList': dirs, 'fileList': files, 'targetDirId': destination,
      'sourceType': '0', 'targetType': '0', 'secret': false })
    else await this.dispatch('DeleteFile', { 'dirList': dirs, 'fileList': files, 'spaceType': '0', 'vipLevel': '0' })
    for (const id of files) this.downloadIds.delete(id)
  }

  private target(item: DriveFile): WoTarget {
    const known = this.downloadIds.get(item.id)
    if (this.closed || !known || this.listing.has(known.parent) || item.folder || item.downloadBlocked || item.grant !== known.revision ||
      item.name !== known.name || item.bytes !== known.bytes || item.modified !== known.modified) {
      throw new Error('联通云盘未能确认对应文件，请刷新目录')
    }
    return known
  }

  private checkDownload(item: DriveFile, expected: WoTarget): void {
    if (this.target(item) !== expected || !AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开')
  }

  private async available(url: string, item: DriveFile, expected: WoTarget): Promise<boolean> {
    this.checkDownload(item, expected)
    if (!publicContent('wopan', url) || !/^https:\/\/[a-z0-9.-]+\.pan\.wo\.cn(?::443)?\//i.test(url)) {
      throw new Error('联通云盘未返回有效下载节点')
    }
    const headers = this.downloadHeaders(url)
    headers['Range'] = 'bytes=0-0'
    headers['Accept-Encoding'] = 'identity'
    let status = 0
    let fields: rcp.ResponseHeaders = {}
    let count = 0
    const events: rcp.HttpEventsHandler = {
      onHeaderReceive: (value: rcp.ResponseHeaders) => { fields = value }
    }
    if (deviceInfo.sdkApiVersion >= 20) {
      events.onStatusCodeReceive = (value: number) => { status = value }
    }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 8000 } },
      tracing: { httpEventsHandler: events }
    } })
    this.probes.add(client)
    try {
      const request = new rcp.Request(url, 'GET', headers)
      request.destination = (part: ArrayBuffer): void => {
        if (count > 1) return
        count += part.byteLength
        if (count > 1) {
          // Some nodes ignore Range. Do not fetch an entire file just to
          // check its length. API 20+ exposes the status before cancellation.
          try { client.cancel(request) } catch {}
        }
      }
      try {
        const response = await client.fetch(request)
        status = response.statusCode
        fields = response.headers
      } catch {
        this.checkDownload(item, expected)
        if (count <= 1 || !status) throw new Error('联通云盘下载节点检查失败，请稍后重试')
      }
      this.checkDownload(item, expected)
      if ([500, 502, 503, 504].includes(status) && !woHeaderValue(fields, 'retry-after') &&
        !woHeaderValue(fields, 'www-authenticate')) return false
      const length = woHeaderValue(fields, 'content-length')
      const range = woHeaderValue(fields, 'content-range')
      const type = woHeaderValue(fields, 'content-type').split(';')[0].trim().toLowerCase()
      const encoding = woHeaderValue(fields, 'content-encoding').toLowerCase()
      if ((encoding && encoding !== 'identity') || type === 'text/html' || type === 'application/xhtml+xml') {
        throw new Error('联通云盘未返回文件内容')
      }
      if (status === 206 && count === 1 && (!length || length === '1') &&
        range.toLowerCase() === 'bytes 0-0/' + expected.bytes) return true
      if (status === 200 && !range && length === String(expected.bytes) &&
        (count === expected.bytes || (count > 1 && count < expected.bytes))) return true
      if (status === 416 && !expected.bytes && range === 'bytes */0') return true
      throw new Error('联通下载请求被拒绝或文件已变化，请刷新目录')
    } finally {
      this.probes.delete(client)
      try { client.close() } catch {}
    }
  }

  async direct(item: DriveFile): Promise<string> {
    const scope = this.spaces().locate(item.id, false, item)
    const target = this.target(item)
    const original = await this.requestDownload(target.fid, false, target)
    if (this.target(item) !== target) throw new Error('联通云盘文件已变化，请刷新目录')
    this.spaces().locate(item.id, false, item)
    if (scope || !/^https:\/\/[a-z0-9.-]+\.pan\.wo\.cn(?::443)?\//i.test(original)) return original
    if (await this.available(original, item, target)) return original
    // Only a proven unavailable personal node may use the alternate API.
    // Re-read membership so a removed, moved or replaced file cannot reuse a grant.
    this.checkDownload(item, target)
    await this.list(target.parent)
    this.checkDownload(item, target)
    const fresh = await this.requestDownload(target.fid, true, target)
    if (fresh === original || !await this.available(fresh, item, target)) {
      throw new Error('联通下载节点暂时不可用，请稍后重试')
    }
    return fresh
  }

  async shareFiles(shareId: string, folder: string): Promise<Json[]> {
    if (!/^[a-zA-Z0-9_-]{1,200}$/.test(shareId) || !/^[a-zA-Z0-9_-]{1,256}$/.test(folder)) {
      throw new Error('联通分享目录标识无效')
    }
    const data = await this.dispatch('QueryShareFiles', { 'directoryId': folder, 'id': shareId })
    if (!woAllowed(data)) throw new Error('联通云盘未授权此分享目录下载')
    return dataRows(data['files'])
  }

  allowsShare(row: Json): boolean {
    return !this.closed && woAllowed(row)
  }

  async downloadByFid(fid: string, file?: DriveFile): Promise<string> {
    // Share authorization does not grant personal-space fallback.
    if (file && (file.folder || file.downloadBlocked || file.grant !== fid)) throw new Error('联通分享文件已变化')
    return this.requestDownload(fid, false, undefined, file)
  }

  private async requestDownload(fid: string, alternate: boolean, source?: WoTarget, share?: DriveFile): Promise<string> {
    if (!fid || fid.length > 512 || /[\x00-\x1f\x7f]/.test(fid)) throw new Error('联通文件标识无效')
    if (alternate && (!source || source.id.startsWith('@') || source.fid !== fid)) throw new Error('联通下载请求无效')
    const data = alternate ? await this.dispatch('GetDownloadUrl', { 'spaceType': '0', 'fidList': [fid] }) :
      await this.dispatch('GetDownloadUrlV2', { 'type': '1', 'fidList': [fid] })
    const rows = dataRows(data['list']).filter((row: Json) => field(row, ['fid']) === fid)
    if (rows.length !== 1) throw new Error('联通云盘未返回对应文件的下载地址')
    const matched = rows[0]
    if (!woAllowed(data) || !woAllowed(matched)) throw new Error('联通云盘未授权此文件下载或文件已变化')
    if (share && ((matched['fileId'] !== undefined && field(matched, ['fileId']) !== share.id) ||
      (matched['fileName'] !== undefined && field(matched, ['fileName']) !== share.name) ||
      (share.exactBytes !== false && ['fileSize', 'size'].some((key: string) => matched[key] !== undefined &&
        field(matched, [key]) !== String(share.bytes))))) throw new Error('联通分享文件已变化，请重新选择')
    if (source) {
      const scope = this.spaces().locate(source.parent, true)
      const parent = scope ? scope.id || '0' : source.parent
      if ((matched['fileId'] !== undefined && field(matched, ['fileId']) !== source.remoteId) ||
        (matched['fileName'] !== undefined && field(matched, ['fileName']) !== source.name) ||
        (matched['parentDirectoryId'] !== undefined && field(matched, ['parentDirectoryId']) !== parent) ||
        (matched['spaceType'] !== undefined && field(matched, ['spaceType']) !== (scope ? '1' : '0')) ||
        (matched['fileSize'] !== undefined && field(matched, ['fileSize']) !== String(source.bytes)) ||
        (matched['size'] !== undefined && field(matched, ['size']) !== String(source.bytes))) {
        throw new Error('联通云盘未授权此文件下载或文件已变化')
      }
    }
    return checkLink(field(matched, ['downloadUrl']))
  }

  downloadHeaders(_url: string): Fields {
    return { 'Referer': 'https://pan.wo.cn/', 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36' }
  }
}
