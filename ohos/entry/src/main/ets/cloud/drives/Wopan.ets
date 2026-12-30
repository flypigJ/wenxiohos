import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hash as woHash } from '@kit.CoreFileKit'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { AccountStore } from '../AccountStore'
import { publicAllowed, publicContent } from '../ContentLinks'
import { DriveFile, fileType } from '../Files'
import { FamilyEntry, FamilySpaces } from './FamilySpaces'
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
  home?: FamilyEntry
  entry?: FamilyEntry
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
  for (const key of ['deleted', 'isDeleted', 'forbidDownload', 'downloadBlocked', 'forbidden', 'restricted', 'isRestricted', 'blocked']) {
    if (row[key] !== undefined && !['false', '0'].includes(String(row[key]).toLowerCase())) return false
  }
  return (row['code'] === undefined || /^(?:0+|200)$/.test(String(row['code']))) &&
    (row['success'] === undefined || ['true', '1'].includes(String(row['success']).toLowerCase())) &&
    !row['error'] && !['denied', 'forbidden', 'blocked', 'restricted', 'failed',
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
  private downloadFamily: string = ''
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
    const restricted = !woAllowed(result) || !woAllowed(resp)
    if (restricted && (key === 'GetDownloadUrl' || key === 'GetDownloadUrlV2')) throw new Error('联通云盘未授权此操作')
    const value = resp['DATA']
    if (!value) return {}
    // DriveTransport preserves numeric identifiers in plain JSON. Do the
    // same for DATA envelopes so adjacent large file IDs stay distinct.
    const decoded = typeof value === 'string' ? JSON.parse((await woEnvelope(value, codec, false))
      .replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object : value
    // The legacy download dispatcher returns DATA as an array, V2 wraps it.
    if (key === 'GetDownloadUrl' && Array.isArray(decoded)) return { 'list': decoded }
    const data = record(decoded)
    if (restricted && (key === 'FamilyUserCurrentEncode' || key === 'QueryAllFiles')) data['canDownload'] = false
    return data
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

  private familyAllowed(data: Json, home: string): boolean {
    return woAllowed(data) && field(data, ['defaultHomeId']) === home &&
      (data['familyId'] === undefined || field(data, ['familyId']) === home)
  }

  private confirmFamilyDownload(data: Json, home: string): boolean {
    if (this.familyAllowed(data, home)) {
      this.downloadFamily = home
      return true
    }
    // Membership can still allow browsing. A child listing cannot override
    // a refusal from the household or revive its previously issued grants.
    this.downloadFamily = ''
    this.downloadIds.forEach((entry: WoTarget, id: string) => {
      if (entry.home) this.downloadIds.delete(id)
    })
    return false
  }

  async list(parent: string): Promise<DriveFile[]> {
    const spaces = this.spaces()
    if (parent === '@spaces') {
      const version = spaces.begin()
      const data = await this.dispatch('FamilyUserCurrentEncode', {})
      const home = field(data, ['defaultHomeId'])
      if (!home) throw new Error('联通云盘未返回家庭空间信息')
      const roots = spaces.publish(version, home === '0' ? [] :
        [{ id: home, name: field(data, ['defaultHomeName', 'groupName']) || '家庭云',
          downloadBlocked: !this.familyAllowed(data, home) }])
      this.family = home
      this.confirmFamilyDownload(data, home)
      return roots
    }
    const scope = spaces.locate(parent, true)
    const home = scope ? spaces.locate(scope.space, true) : undefined
    const listing = new Listing()
    const generation = ++this.revision
    this.listing.set(parent, generation)
    const downloads = new Map<string, string>()
    let denied = false
    for (let page = 0; page < 200; page++) {
      const args: Json = { 'spaceType': scope ? '1' : '0', 'parentDirectoryId': scope ? scope.id || '0' : parent,
        'pageNum': page, 'pageSize': 100, 'sortRule': 1 }
      if (scope) args['familyId'] = scope.family
      const data = await this.dispatch('QueryAllFiles', args)
      if (scope && (spaces.locate(scope.space, true) !== home ||
        (data['familyId'] !== undefined && field(data, ['familyId']) !== scope.family))) throw new Error('联通家庭空间已变化')
      if (this.closed || this.listing.get(parent) !== generation ||
        (data['parentDirectoryId'] !== undefined && field(data, ['parentDirectoryId']) !== args['parentDirectoryId']) ||
        (data['spaceType'] !== undefined && field(data, ['spaceType']) !== args['spaceType'])) {
        throw new Error('联通云盘目录已变化，请刷新后重试')
      }
      const rows = dataRows(data['files'])
      if (scope && !woAllowed(data)) denied = true
      for (const entry of rows) {
        const id = field(entry, ['id', 'fileId'])
        const type = field(entry, ['type'])
        if (type !== '0' && type !== '1') throw new Error('联通网盘项目类型无效')
        if (scope && entry['familyId'] !== undefined && field(entry, ['familyId']) !== scope.family) throw new Error('联通家庭空间已变化')
        const name = field(entry, ['name', 'fileName'])
        const size = field(entry, ['size', 'fileSize'])
        listing.add(id, name, type === '0', size,
          field(entry, ['createTime']), thumbnail(this.login.platform, entry))
        if (scope && !woAllowed(entry)) listing.files[listing.files.length - 1].downloadBlocked = true
        if (type === '1' && woAllowed(data) && woAllowed(entry) &&
          (entry['fileId'] === undefined || field(entry, ['fileId']) === id) &&
          (entry['fileName'] === undefined || field(entry, ['fileName']) === name) &&
          (entry['fileSize'] === undefined || field(entry, ['fileSize']) === size) &&
          (entry['parentDirectoryId'] === undefined || field(entry, ['parentDirectoryId']) === args['parentDirectoryId']) &&
          (entry['spaceType'] === undefined || field(entry, ['spaceType']) === args['spaceType'])) {
          downloads.set(id, field(entry, ['fid']))
        }
      }
      if (rows.length < 100) {
        const files = spaces.children(listing.files, scope, '', denied || !!scope && scope.family !== this.downloadFamily)
        this.listing.delete(parent)
        const live = new Set<string>()
        for (const file of files) {
          if (file.folder) continue
          const entry = spaces.locate(file.id, false)
          const raw = entry?.id ?? file.id
          const fid = downloads.get(raw)
          if (!fid || file.downloadBlocked) {
            this.downloadIds.delete(file.id)
            file.downloadBlocked = true
            continue
          }
          // An opaque revision distinguishes reused directory IDs without
          // publishing the provider's content identifier outside the adapter.
          const previous = this.downloadIds.get(file.id)
          if (previous && previous.home === home && previous.entry === entry && previous.parent === parent &&
            previous.fid === fid && previous.name === file.name &&
            previous.bytes === file.bytes && previous.modified === file.modified) {
            file.grant = previous.revision
            if (previous.contentRevision) file.contentRevision = previous.contentRevision
          } else {
            if (!this.namespace) this.namespace = util.generateRandomUUID(true)
            file.grant = this.namespace + ':' + String(++this.revision)
            file.contentRevision = this.contentRevision(parent, file.id, fid)
            this.downloadIds.set(file.id, { id: file.id, remoteId: raw, parent, name: file.name, bytes: file.bytes,
              modified: file.modified, fid, home, entry, revision: file.grant, contentRevision: file.contentRevision })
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
    this.spaces().locate(item.id, false, item)
    this.parentScope(known)
    return known
  }

  // Use only entries issued by this adapter. A household which disappears
  // and later returns under the same ID must not revive an old file grant.
  private parentScope(target: WoTarget): FamilyEntry | undefined {
    const spaces = this.spaces()
    const parent = spaces.locate(target.parent, true)
    const file = spaces.locate(target.id, false)
    if (!parent && !file && !target.home) return undefined
    if (!parent || !file || !target.home || file !== target.entry || file.blocked ||
      file.space !== parent.space || file.id !== target.remoteId ||
      parent.family !== this.family || spaces.locate(parent.space, true) !== target.home) {
      throw new Error('联通家庭空间已变化')
    }
    return parent
  }

  private checkDownload(item: DriveFile, expected: WoTarget): void {
    if (this.target(item) !== expected || !AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开')
  }

  private async available(url: string, item: DriveFile, expected: WoTarget): Promise<boolean | undefined> {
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
    let cancelled = false
    let received = false
    let waiting = false
    const events: rcp.HttpEventsHandler = {
      onHeaderReceive: (value: rcp.ResponseHeaders) => { received = true; fields = value },
      onCanceled: () => { cancelled = true },
      onTimeInfo: (info: rcp.TimeInfo) => {
        // RCP timeout also covers TLS negotiation. Only a completed secure
        // send with no first response byte permits keeping the same URL.
        waiting = info.connectTimeMs > 0 && info.tlsHandshakeTimeMs >= info.connectTimeMs &&
          info.preTransferTimeMs >= info.tlsHandshakeTimeMs && Number.isFinite(info.preTransferTimeMs) &&
          info.startTransferTimeMs === 0 && info.redirectTimeMs === 0
      }
    }
    if (deviceInfo.sdkApiVersion >= 20) {
      events.onStatusCodeReceive = (value: number) => { received = true; status = value }
    }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 8000 } },
      tracing: { httpEventsHandler: events, collectTimeInfo: true }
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
      } catch (error) {
        this.checkDownload(item, expected)
        const code = (error as BusinessError)?.code
        if (code === 1007900028 && waiting && !cancelled && !received && !count && !status && expected.bytes > 0) {
          return undefined
        }
        // Only our own size guard may interrupt a successful unbounded 200.
        if (count <= 1 || status !== 200 || code !== 1007900992) {
          throw new Error('联通云盘下载节点检查失败，请稍后重试')
        }
      }
      this.checkDownload(item, expected)
      const length = woHeaderValue(fields, 'content-length')
      const range = woHeaderValue(fields, 'content-range')
      const type = woHeaderValue(fields, 'content-type').split(';')[0].trim().toLowerCase()
      const encoding = woHeaderValue(fields, 'content-encoding').toLowerCase()
      // Business refusals and throttles can arrive as HTTP 5xx as well.
      // An ambiguous or truncated reply never authorizes a second endpoint.
      if ([500, 502, 503, 504].includes(status) && !cancelled && !count && !range &&
        (!length || length === '0') && (!type || type === 'text/plain') && (!encoding || encoding === 'identity') &&
        !Object.keys(fields).some((key: string) =>
          /retry-after|auth|rate-?limit|location|captcha|challenge|error|thrott|forbid|denied|transfer-encoding/i.test(key))) return false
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
    const target = this.target(item)
    const original = await this.requestDownload(target.fid, false, target)
    if (this.target(item) !== target) throw new Error('联通云盘文件已变化，请刷新目录')
    if (!/^https:\/\/[a-z0-9.-]+\.pan\.wo\.cn(?::443)?\//i.test(original)) return original
    const available = await this.available(original, item, target)
    this.checkDownload(item, target)
    if (available !== false) return original
    if (target.home) {
      const membership = await this.dispatch('FamilyUserCurrentEncode', {})
      this.checkDownload(item, target)
      if (!this.confirmFamilyDownload(membership, target.home.family)) {
        throw new Error('联通家庭空间已变化')
      }
    }
    // Only a confirmed node outage can reach the scoped alternate API.
    // Re-list the original parent and require the exact grant to survive.
    await this.list(target.parent)
    this.checkDownload(item, target)
    const fresh = await this.requestDownload(target.fid, true, target)
    if (fresh === original || await this.available(fresh, item, target) === false) {
      throw new Error('联通下载节点暂时不可用，请稍后重试')
    }
    this.checkDownload(item, target)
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
    if (alternate && (!source || share || source.fid !== fid || this.downloadIds.get(source.id) !== source ||
      this.listing.has(source.parent) || !AccountStore.valid(this.login))) throw new Error('联通下载请求无效')
    const scope = source ? this.parentScope(source) : undefined
    const params: Json = { 'fidList': [fid] }
    if (alternate) {
      params['spaceType'] = scope ? '1' : '0'
      if (scope) params['familyId'] = scope.family
    } else params['type'] = '1'
    const data = await this.dispatch(alternate ? 'GetDownloadUrl' : 'GetDownloadUrlV2', params)
    const rows = dataRows(data['list']).filter((row: Json) => field(row, ['fid']) === fid)
    if (rows.length !== 1) throw new Error('联通云盘未返回对应文件的下载地址')
    const matched = rows[0]
    if (!woAllowed(data) || !woAllowed(matched)) throw new Error('联通云盘未授权此文件下载或文件已变化')
    if (share && ((matched['fileId'] !== undefined && field(matched, ['fileId']) !== share.id) ||
      (matched['fileName'] !== undefined && field(matched, ['fileName']) !== share.name) ||
      (share.exactBytes !== false && ['fileSize', 'size'].some((key: string) => matched[key] !== undefined &&
        field(matched, [key]) !== String(share.bytes))))) throw new Error('联通分享文件已变化，请重新选择')
    if (source) {
      this.parentScope(source)
      const parent = scope ? scope.id || '0' : source.parent
      const expected: Fields = { 'fileId': source.remoteId, 'fileName': source.name, 'parentDirectoryId': parent,
        'spaceType': scope ? '1' : '0', 'fileSize': String(source.bytes), 'size': String(source.bytes), 'fid': fid }
      if (scope) expected['familyId'] = scope.family
      for (const reply of [data, matched]) {
        if (Object.keys(expected).some((key: string) => reply[key] !== undefined &&
          field(reply, [key]) !== expected[key])) throw new Error('联通云盘未授权此文件下载或文件已变化')
      }
    }
    return checkLink(field(matched, ['downloadUrl']))
  }

  downloadHeaders(_url: string): Fields {
    return { 'Referer': 'https://pan.wo.cn/', 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36' }
  }
}
