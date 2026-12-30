import { util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { contentMd5, DriveFile, fileKey } from '../Files'
import { publicAllowed } from '../ContentLinks'
import { Pan123Content, pan123Headers, pan123Original } from '../Pan123Content'
import { Pan123Listing } from '../Pan123Listing'
import { RestoreRequest, RestoreDetail } from './Protocol'
import { checkRestoreSelection, RestoreTransport } from './RestoreTransport'
import { shareName, ShareOptions, shareReceipt, wrongExpiry } from '../ShareCapabilities'
import { Adapter, Capacity, capacityOf, thumbnail, Json, Fields, Listing, checkLink, dataRows, field, idNumber, query, record } from './Protocol'

// Compatibility with the upstream 123 web request checksum. All inputs are ASCII.
function checksum(text: string): string {
  let value = 0xffffffff
  for (let i = 0; i < text.length; i++) {
    value ^= text.charCodeAt(i)
    for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ ((value & 1) ? 0xedb88320 : 0)
  }
  return ((value ^ 0xffffffff) >>> 0).toString(16)
}

export function webChecksum(path: string, seconds: number, nonce: number): Fields {
  const at = new Date((seconds + 57600) * 1000)
  const stamp = at.toISOString().slice(0, 16).replace(/\D/g, '')
  const table = 'adefghlmyijnopkqrstubcvwsz'
  const key = checksum(stamp.split('').map((s: string) => table.charAt(Number(s))).join(''))
  const tag = checksum(seconds + '|' + nonce + '|' + path + '|web|3|' + key)
  return { 'auth-key': key, 'auth-value': seconds + '-' + nonce + '-' + tag }
}

function unpack(wrapped: string): string {
  if (!wrapped || wrapped.length > 32768) throw new Error('无法识别下载地址')
  let encoded = wrapped
  if (wrapped.includes('://')) {
    checkLink(wrapped)
    if (!/^https:\/\/yun\.123pan\.cn(?::443)?\/download-v2\?/i.test(wrapped)) return wrapped
    const params = wrapped.slice(wrapped.indexOf('?') + 1).split('&').filter((part: string) => part.startsWith('params='))
    if (params.length !== 1 || wrapped.includes('#')) throw new Error('无法识别下载地址')
    encoded = params[0].slice(7)
  }
  try {
    const value = decodeURIComponent(encoded).replace(/-/g, '+').replace(/_/g, '/')
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(value) || value.length % 4 === 1) throw new Error('format')
    const bytes = new util.Base64Helper().decodeSync(value.padEnd(Math.ceil(value.length / 4) * 4, '='))
    return checkLink(util.TextDecoder.create('utf-8').decodeToString(bytes))
  } catch { throw new Error('无法识别下载地址') }
}

interface Location {
  parent: string
  generation: number
  version: string
  name: string
  folder: boolean
  bytes: number
  modified?: number
  md5?: string
  etag: string
  s3: string
  blocked: boolean
}

interface PanDirectory {
  generation: number
  keys: string[]
}

// Keep opaque service fields on this adapter. ArkUI may clone the selected
// row, and a fresh account reader must be able to verify the same version.
function panVersion(values: string[]): string {
  const key = hash.createHash('sha256')
  key.update(new util.TextEncoder().encodeInto(JSON.stringify(values)).buffer as ArrayBuffer)
  return key.digest().toLowerCase()
}

// Only the original 123 Etag can supply a content digest. An alias may
// invalidate a conflicting response, but cannot promote an absent Etag.
export function panFileMatches(row: Json, parent: string, id: string, bytes: number, digest: string): boolean {
  if (!digest || (id && !/^[1-9]\d{0,31}$/.test(id)) || bytes <= 0) return false
  const fields: Fields = { 'ParentFileId': parent, 'parentFileId': parent, 'parent_id': parent, 'parent_file_id': parent,
    'FileId': id, 'fileId': id, 'file_id': id, 'id': id, 'Size': String(bytes), 'size': String(bytes), 'Type': '0', 'type': '0' }
  for (const key of Object.keys(fields)) {
    if (row[key] !== undefined && (!fields[key] || field(row, [key]) !== fields[key])) return false
  }
  for (const key of ['Etag', 'ETag', 'etag', 'md5', 'MD5']) {
    if (key === 'Etag' && row[key] === '') continue
    if (row[key] !== undefined && contentMd5(field(row, [key])) !== digest) return false
  }
  return true
}

// The upload result lives under data. Do not discard failures on the envelope
// and then interpret a nested Reuse=false as permission for a second write.
function checkPanUploadEnvelope(row: Json): void {
  if (['success', 'ok'].some((key: string) => row[key] !== undefined && !['1', 'true'].includes(String(row[key]))) ||
    ['errorCode', 'error_code', 'errno', 'errNo'].some((key: string) => row[key] !== undefined && field(row, [key]) !== '0') ||
    ['Code', 'resultCode'].some((key: string) => row[key] !== undefined &&
      !/^(0|200|201|204|ok|success)$/i.test(field(row, [key]))) ||
    (row['error'] && !['0', 'false'].includes(String(row['error']))) ||
    /^(failed|error|denied|canceled|cancelled|rejected)$/i.test(field(row, ['status'])) ||
    /^(0|false|failed|error|denied|rejected)$/i.test(String(row['state'])) ||
    row['Reuse'] !== undefined || row['Info'] !== undefined || row['FileId'] !== undefined) throw new Error('receipt')
}

// Personal share saves have their own official mshare host and task API.
// No ordinary web checksum or cookie is sent to an mshare node.
interface PanSelection {
  fileList: Json[]
  shareKey: string
  sharePwd: string
  currentLevel: number
  superAdmin: null
}

interface PanSave {
  id: string
  folder: boolean
  node: string
  name: string
  content: string
  reportedId?: string
}

function panSaveKey(id: string, folder: boolean): string {
  return (folder ? 'd:' : 'f:') + id
}

function preparePanSave(input: RestoreRequest, target: string): PanSave[] {
  checkRestoreSelection(input, 'pan123')
  const details = input.details
  if (!details || details.length !== input.items.length || !/^(?:0|[1-9]\d{0,15})$/.test(target)) {
    throw new Error('请重新选择 123 分享文件和目标目录')
  }
  const parent = idNumber(target)
  const grants = new Map<string, RestoreDetail>()
  for (const detail of details) {
    if (typeof detail.folder !== 'boolean') throw new Error('123 分享文件类型不明确，请刷新目录')
    const key = panSaveKey(detail.id, detail.folder)
    if (grants.has(key)) throw new Error('123 分享文件重复')
    grants.set(key, detail)
  }
  // Validate and freeze the whole batch before issuing the first write.
  return input.items.map((item: DriveFile): PanSave => {
    const data = grants.get(panSaveKey(item.id, item.folder))
    const s3 = data?.s3 ?? ''
    const etag = data?.etag ?? ''
    const storage = data?.storage ?? ''
    if (typeof s3 !== 'string' || typeof etag !== 'string' || typeof storage !== 'string' ||
      !/^[1-9]\d{0,15}$/.test(item.id) || !/^[a-zA-Z0-9]{1,63}(?:-[a-zA-Z0-9_.-]{1,380})?$/.test(s3) ||
      etag.length > 256 || storage.length > 256 || /[\x00-\x1f\x7f]/.test(etag + storage)) {
      throw new Error('123 分享节点或文件信息无效，请重新打开分享')
    }
    const id = idNumber(item.id)
    const file: Json = { 'fileID': id, 'fileId': id, 'size': item.bytes, 'etag': etag, 'type': item.folder ? 1 : 0,
      'parentFileID': parent, 'parentFileId': parent, 'fileName': item.name, 'driveID': 0, 'driveId': 0,
      's3keyFlag': s3, 'S3KeyFlag': s3, 'StorageNode': storage }
    const payload: PanSelection = { fileList: [file], shareKey: input.shareId, sharePwd: input.code,
      currentLevel: 1, superAdmin: null }
    return { id: item.id, folder: item.folder, node: s3.split('-')[0], name: item.name, content: JSON.stringify(payload) }
  })
}

function checkPanTask(data: Json, task: string, source: PanSave, target: string): void {
  for (const key of ['taskID', 'taskId']) {
    if (data[key] !== undefined && field(data, [key]) !== task) throw new Error('123 转存任务编号不匹配')
  }
  for (const key of ['parentFileID', 'parentFileId', 'ParentFileId']) {
    if (data[key] !== undefined && field(data, [key]) !== target) throw new Error('123 转存目标目录不匹配')
  }
  // A provisional ID may invalidate a later reply, but is never a successful receipt.
  const id = field(data, ['newFileId'])
  if (id && id !== '0') {
    if (!/^[1-9]\d{0,15}$/.test(id) || !Number.isSafeInteger(Number(id)) ||
      (source.reportedId && source.reportedId !== id)) throw new Error('123 转存结果编号不匹配')
    source.reportedId = id
  }
  const type = source.folder ? '1' : '0'
  const expected: Fields = { 'srcId': source.id, 'srcID': source.id, 'srcType': type, 'type': type, 'Type': type,
    'fileType': type, 'FileType': type, 'fileName': source.name, 'FileName': source.name }
  if (Object.keys(expected).some((key: string) => data[key] !== undefined && field(data, [key]) !== expected[key]) ||
    ['failed', 'error', 'cancelled', 'canceled'].includes(field(data, ['state']).toLowerCase()) ||
    ['-1', '4', '5'].includes(field(data, ['status']))) throw new Error('123 转存任务失败，请刷新目标目录')
}

export class Pan123 extends Adapter {
  private restoring?: RestoreTransport
  private restoreSubject: string = ''
  private content?: Pan123Content
  private pages?: Pan123Listing
  private retired: boolean = false
  // A fork must remember conflicting kinds seen by the browser or another
  // fork. These typed IDs can only veto an operation, never authorize one.
  private seenKinds: Set<string> = new Set()

  inheritKinds(owner: Pan123): void {
    if (this.retired || owner.retired || this.generation !== 0 || this.login !== owner.login) {
      throw new Error('登录状态已变更，请重新打开网盘')
    }
    this.seenKinds = owner.seenKinds
  }

  close(): void {
    this.retired = true
    this.restoreSubject = ''
    this.seenKinds = new Set()
    this.metadata.clear()
    this.children.clear()
    this.pages?.close()
    this.restoring?.close()
    this.content?.cancel()
    super.close()
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    if (this.retired || this.restoring) throw new Error('请核对当前转存任务')
    const jobs = preparePanSave(request, destination)
    // Only the service response obtained by this adapter can verify an
    // alternate destination. Never substitute the subject stored at login.
    const port = new RestoreTransport(this.login, this.restoreSubject)
    this.restoreSubject = ''
    this.restoring = port
    const tasks = new Set<string>()
    const saved: string[] = []
    const reserved = new Set<string>(jobs.map((source: PanSave) => panSaveKey(source.id, source.folder)))
    const uuid = this.uuid.replace(/-/g, '')
    try {
      for (const job of jobs) {
        const created = await port.pan(job.node, uuid, job.content)
        const task = field(created, ['taskID'])
        if (!/^[a-zA-Z0-9_-]{1,256}$/.test(task) || task === '0' || tasks.has(task)) {
          throw new Error('123 转存未返回有效的任务 ID，请先刷新目标目录')
        }
        tasks.add(task)
        checkPanTask(created, task, job, destination)
        const result = await this.pollSave(port, uuid, task, job, destination)
        if (result) {
          const key = panSaveKey(result, job.folder)
          if (result === destination || reserved.has(key)) throw new Error('123 转存结果编号不明确，请核对目录')
          reserved.add(key)
        }
        saved.push(result)
      }
      return saved
    } finally {
      port.close()
      this.restoring = undefined
    }
  }

  private async pollSave(port: RestoreTransport, uuid: string, task: string, job: PanSave,
    target: string): Promise<string> {
    for (let attempt = 0; attempt < 15; attempt++) {
      port.check()
      await new Promise<void>((resolve) => setTimeout(resolve, 1000))
      const data = await port.pan(job.node, uuid, '', task)
      checkPanTask(data, task, job, target)
      const status = field(data, ['status'])
      const state = field(data, ['state']).toLowerCase()
      if (['0', '1'].includes(status) || ['waiting', 'pending', 'running', 'processing'].includes(state)) continue
      let id = ''
      for (const key of ['newFileId', 'FileId', 'fileId']) {
        if (data[key] === undefined) continue
        const value = field(data, [key])
        if (!/^[1-9]\d{0,15}$/.test(value) || !Number.isSafeInteger(Number(value)) ||
          (id && id !== value) || (job.reportedId && job.reportedId !== value)) {
          throw new Error('123 转存返回的文件编号无效，请刷新目录')
        }
        id = value
      }
      if (data['finished'] !== undefined && !['1', 'true'].includes(String(data['finished']))) continue
      // The task endpoint also uses generic file IDs to signal completion.
      // Only newFileId explicitly identifies the copy for later removal.
      if (data['finished'] !== undefined || ['2', '3'].includes(status) ||
        ['success', 'done', '2'].includes(state) || id) return data['newFileId'] === undefined ? '' : id
    }
    throw new Error('123 转存任务超时，请稍后刷新网盘确认')
  }

  private metadata: Map<string, Location> = new Map()
  private children: Map<string, PanDirectory> = new Map()
  private generation: number = 0
  private uuid: string = util.generateRandomUUID(true)

  private async call(route: string, body?: Json, params?: Fields, beforeSend?: () => void): Promise<Json> {
    const bytes = cryptoFramework.createRandom().generateRandomSync(4).data
    const nonce = (bytes[0] * 16777216 + bytes[1] * 65536 + bytes[2] * 256 + bytes[3]) % 10000000
    const headers = webChecksum(route, Math.floor(Date.now() / 1000), nonce)
    headers['authorization'] = 'Bearer ' + this.login.access
    headers['platform'] = 'web'
    headers['app-version'] = '3'
    headers['loginuuid'] = this.uuid
    const response = await this.http.send({ method: body ? 'POST' : 'GET', path: route + (params ? '?' + query(params) : ''),
      headers, body: body ? JSON.stringify(body) : undefined, beforeSend })
    const code = field(response, ['code'])
    if (route === '/b/api/file/list/new' && !body && (code === '429' || code === '100011')) throw Pan123Listing.limited
    if (code === '401' || code === '20101') throw new Error('123 登录已失效，请重新登录')
    if (code !== '0' || response['success'] === false) {
      throw new Error('123 网盘拒绝请求，请检查登录和文件状态')
    }
    if (route === '/b/api/file/upload_request') checkPanUploadEnvelope(response)
    const data: Json = response['data'] ? record(response['data']) : {}
    if (route === '/api/file/download_info' && (!publicAllowed(response) || !publicAllowed(data) ||
      response['error'] || data['error'] || data['success'] === false ||
      data['code'] !== undefined && field(data, ['code']) !== '0')) {
      throw new Error('网盘不允许下载此文件')
    }
    if (route === '/b/api/file/list/new' && !publicAllowed(response)) data['CanDownload'] = false
    return data
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    const selected = this.shareSelection(items, pass, days, options)
    const ids = selected.map((id: string) => {
      if (!/^[1-9]\d*$/.test(id)) throw new Error('请选择有效的 123 网盘文件')
      return idNumber(id)
    })
    const expiry = days === 0 ? '2099-12-12T08:00:00+08:00' :
      new Date(Date.now() + days * 86400000 + 8 * 3600000).toISOString().slice(0, 19) + '+08:00'
    const body: Json = { 'driveId': 0, 'fileIdList': ids.length === 1 ? ids[0] : ids,
      'expiration': expiry, 'shareName': shareName(items, options?.title), 'event': 'shareCreate', 'fileNum': ids.length,
      'shareModality': 4, 'trafficLimitSwitch': 1, 'trafficLimit': 0, 'trafficSwitch': 1, 'fillPwdSwitch': 0 }
    if (pass) body['sharePwd'] = pass
    const check = this.selection(items)
    const result = await this.call('/b/api/share/create', body, undefined, check)
    check()
    const links: Json = result['shareLinkList'] ? record(result['shareLinkList']) : {}
    const list = links['list']
    const first = Array.isArray(list) && list.length ? (list as Object[])[0] : ''
    return shareReceipt('pan123', pass, days, {
      id: field(result, ['ShareKey']), url: typeof first === 'string' && first ? first : field(links, ['standBy']),
      password: result['sharePwd'] !== undefined ? result['sharePwd'] : result['SharePwd'],
      invalid: wrongExpiry(expiry, result['expiration']) || (result['fileNum'] !== undefined &&
        field(result, ['fileNum']) !== String(ids.length)) ||
        (result['SharePwd'] !== undefined && field(result, ['SharePwd']) !== pass)
    }, options)
  }

  async identify(): Promise<string> {
    this.restoreSubject = ''
    const data = await this.call('/b/api/user/info')
    const keys = ['UID', 'Uid', 'uid', 'UserId', 'userId']
    const subject = field(data, keys)
    if (this.retired || data['error'] ||
      (data['success'] !== undefined && !['1', 'true'].includes(String(data['success']))) ||
      (data['code'] !== undefined && field(data, ['code']) !== '0') ||
      keys.some((key: string) => data[key] !== undefined && field(data, [key]) !== subject)) {
      throw new Error('无法确认 123 账号身份')
    }
    this.restoreSubject = subject
    return subject
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = await this.call('/b/api/user/info')
    return capacityOf(field(data, ['SpaceUsed']), field(data, ['SpacePermanent']), 1, [field(data, ['SpaceTemp']) || '0'])
  }

  async list(parent: string): Promise<DriveFile[]> {
    if (this.retired) throw new Error('已停止')
    if (!this.pages) this.pages = new Pan123Listing()
    const pages = this.pages
    const result = new Listing()
    const locations: Location[] = []
    const generation = ++this.generation
    const directory: PanDirectory = { generation, keys: this.children.get(parent)?.keys ?? [] }
    this.children.set(parent, directory)
    let restricted = false
    let cursor = '0'
    do {
      // An explicitly empty continuation token is distinct from both
      // the initial "0" and an absent Next field on the final page.
      result.next('cursor:' + cursor)
      const params: Fields = {
        'driveId': '0', 'limit': '100', 'next': cursor, 'orderBy': 'update_time', 'orderDirection': 'desc',
        'parentFileId': parent, 'trashed': 'false', 'SearchData': '', 'Page': '1', 'OnlyLookAbnormalFile': '0',
        'event': 'homeListFile', 'operateType': '1', 'inDirectSpace': 'false'
      }
      const data = await pages.page(() => this.call('/b/api/file/list/new', undefined, params))
      if (this.retired) throw new Error('已停止')
      if (this.children.get(parent)?.generation !== generation) throw new Error('目录已变更，请刷新')
      if (!publicAllowed(data)) restricted = true
      const raw = data['InfoList'] ?? data['infoList']
      const rows = dataRows(Array.isArray(raw) ? raw : record(raw)['list'])
      for (const row of rows) {
        const id = field(row, ['FileId'])
        const name = field(row, ['FileName'])
        if (['ParentFileId', 'parentFileId', 'parent_id', 'parent_file_id'].some((key: string) =>
          row[key] !== undefined && field(row, [key]) !== parent)) throw new Error('123 网盘返回了其他目录')
        const type = field(row, ['Type'])
        const size = field(row, ['Size'])
        const updated = field(row, ['UpdateAt'])
        result.add(id, name, type === '1', size, updated, thumbnail(this.login.platform, row))
        const etag = field(row, ['Etag'])
        const s3 = field(row, ['S3KeyFlag'])
        const file = result.files[result.files.length - 1]
        const md5 = contentMd5(etag)
        if (panFileMatches(row, parent, file.id, file.bytes, md5)) file.md5 = md5
        const version = type === '0' || type === '1' ? panVersion([this.login.platform, this.login.subject ?? '',
          parent, id, name, type, size, updated, etag, s3]) : ''
        file.listedParent = parent
        file.listedVersion = version
        locations.push({ parent, generation, version, name, folder: file.folder, bytes: file.bytes, modified: file.modified,
          md5: file.md5, etag, s3, blocked: !publicAllowed(row) })
      }
      cursor = field(data, ['Next'])
      if (!rows.length || data['Next'] === undefined || data['Next'] === null || cursor === '-1') {
        // Publish only a complete listing. Retire disappeared rows without
        // dropping an ID already seen in a different directory.
        const keys = result.files.map((file: DriveFile) => fileKey(file))
        if (keys.some((key: string) => (this.metadata.get(key)?.generation ?? 0) > generation)) {
          throw new Error('文件所在目录已变更，请刷新')
        }
        for (const key of directory.keys) {
          if (this.metadata.get(key)?.parent === parent) this.metadata.delete(key)
        }
        result.files.forEach((file: DriveFile, index: number) => {
          const meta = locations[index]
          if (restricted) meta.blocked = true
          if (meta.blocked) file.downloadBlocked = true
          this.metadata.set(keys[index], meta)
          this.seenKinds.add(keys[index])
        })
        directory.keys = keys
        return result.files
      }
      if (!cursor && data['Next'] !== '') throw new Error('123 网盘分页异常，请刷新')
    } while (true)
  }

  async beginUpload(parent: string, name: string, size: number, md5: string): Promise<Json> {
    if (!name || /[\/\\\x00-\x1f]/.test(name) || !Number.isSafeInteger(size) || size < 0 ||
      (size > 0 && !/^[a-f0-9]{32}$/.test(md5))) throw new Error('range')
    const body: Json = { 'driveId': 0, 'duplicate': 1, 'parentFileId': idNumber(parent),
      'fileName': name, 'size': size, 'type': size ? 0 : 1, 'etag': md5 }
    if (!size) body['NotReuse'] = true
    return this.call('/b/api/file/upload_request', body)
  }

  // The signed web session never receives a caller-selected path or host.
  async uploadStep(operation: string, body: Json): Promise<Json> {
    switch (operation) {
      case 'single': return this.call('/b/api/file/s3_upload_object/auth', body)
      case 'part': return this.call('/b/api/file/s3_repare_upload_parts_batch', body)
      case 'complete': return this.call('/b/api/file/upload_complete/v2', body)
      case 'result': {
        const params: Fields = {}
        for (const key of ['StorageNode', 'bucket', 'key', 'uploadId', 'fileId', 'fileSize', 'isMultipart']) {
          if (body[key] !== undefined) params[key] = String(body[key])
        }
        return this.call('/b/api/file/upload_complete/result', undefined, params)
      }
      default: throw new Error('refused')
    }
  }

  async writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void> {
    if (target) {
      if (target.listedParent !== parent) throw new Error('文件位置已变更，请刷新目录')
      await this.writeSelection('/b/api/file/rename', { 'driveId': 0, 'fileId': idNumber(target.id),
        'fileName': name, 'duplicate': 1, 'event': 'fileRename', 'operatePlace': 'right' }, [target])
    } else {
      const result = await this.call('/b/api/file/upload_request', { 'driveId': 0,
        'parentFileId': idNumber(parent), 'fileName': name, 'size': 0, 'type': 1, 'etag': '',
        'duplicate': 1, 'NotReuse': true })
      const detail = result['Info'] ? record(result['Info']) : result
      if (!field(detail, ['FileId', 'fileId'])) throw new Error('未确认新建文件夹，请刷新核对')
      created?.(field(detail, ['FileId', 'fileId']))
    }
  }

  private location(item: DriveFile): Location {
    const data = this.metadata.get(fileKey(item))
    if (this.retired || !data?.version || data.version !== item.listedVersion || data.parent !== item.listedParent ||
      data.name !== item.name || data.folder !== item.folder || data.bytes !== item.bytes || item.exactBytes === false ||
      data.modified !== item.modified || data.md5 !== item.md5 || !/^[1-9]\d*$/.test(item.id)) {
      throw new Error('文件已变更，请刷新目录')
    }
    return data
  }

  // Freeze the exact rows for the account check and receipt. ID-only
  // operations cannot disambiguate a file and folder sharing a numeric ID.
  private selection(items: DriveFile[], typed: boolean = false): () => void {
    const selected = items.map((item: DriveFile) => this.location(item))
    const check = (): void => {
      if (!selected.length || selected.length !== items.length || selected.some((meta: Location, i: number) =>
        this.location(items[i]) !== meta || (!typed && this.seenKinds.has((meta.folder ? 'f:' : 'd:') + items[i].id)))) {
        throw new Error('文件信息不明确，请刷新目录核对')
      }
    }
    check()
    return check
  }

  private async writeSelection(route: string, body: Json, items: DriveFile[], typed: boolean = false): Promise<void> {
    const check = this.selection(items, typed)
    const submitted = new Map<string, Location>()
    for (const item of items) submitted.set(fileKey(item), this.location(item))
    try {
      await this.call(route, body, undefined, check)
      check()
    } finally {
      // The server may have applied a write even if the reply never arrives.
      // Invalidate only its original rows, never a newer listing.
      submitted.forEach((row: Location, key: string) => {
        if (this.metadata.get(key) !== row) return
        this.metadata.delete(key)
        const directory = this.children.get(row.parent)
        if (directory) directory.generation = ++this.generation
      })
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    if (destination) {
      const ids = items.map((f: DriveFile): Json => ({ 'FileId': idNumber(f.id) }))
      await this.writeSelection('/b/api/file/mod_pid', { 'fileIdList': ids, 'parentFileId': idNumber(destination),
        'event': 'fileMove', 'operatePlace': 1 }, items)
    } else {
      const trash = items.map((f: DriveFile): Json => {
        const meta = this.location(f)
        return { 'FileId': idNumber(f.id), 'FileName': f.name, 'Type': f.folder ? 1 : 0, 'Size': f.bytes,
          'S3KeyFlag': meta.s3, 'Etag': meta.etag }
      })
      await this.writeSelection('/b/api/file/trash', { 'driveId': 0, 'fileTrashInfoList': trash,
        'operation': true, 'event': 'intoRecycle', 'operatePlace': 1, 'safeBox': false }, items, true)
    }
  }

  async direct(item: DriveFile): Promise<string> {
    if (this.retired || item.folder || item.downloadBlocked) throw new Error('请选择可下载的文件')
    const meta = this.location(item)
    if (meta.blocked) throw new Error('网盘不允许下载此文件')
    const data = await this.call('/api/file/download_info', { 'driveId': 0, 'type': 0, 'etag': meta.etag,
      'fileId': idNumber(item.id), 's3keyFlag': meta.s3, 'fileName': item.name, 'size': item.bytes },
      undefined, this.selection([item], true))
    if (this.retired || this.content || this.location(item) !== meta) throw new Error('请重新打开文件')
    if (['FileId', 'fileId'].some((key: string) => data[key] !== undefined && field(data, [key]) !== item.id) ||
      ['ParentFileId', 'parentFileId'].some((key: string) => data[key] !== undefined && field(data, [key]) !== meta.parent) ||
      ['S3KeyFlag', 's3keyFlag'].some((key: string) => data[key] !== undefined && field(data, [key]) !== meta.s3) ||
      (data['FileName'] !== undefined && field(data, ['FileName']) !== item.name) ||
      (data['Type'] !== undefined && field(data, ['Type']) !== '0') ||
      (item.bytes > 0 && data['Size'] !== undefined && field(data, ['Size']) !== String(item.bytes)) ||
      (meta.etag && data['Etag'] !== undefined && field(data, ['Etag']) !== meta.etag)) {
      throw new Error('123 网盘文件已变化，请刷新后再下载')
    }
    const content = new Pan123Content()
    this.content = content
    try {
      const url = await content.resolve(unpack(field(data, ['DownloadUrl'])), item)
      if (this.retired || this.location(item) !== meta) throw new Error('请重新打开文件')
      return url
    } finally { this.content = undefined }
  }

  downloadHeaders(url: string): Fields {
    return !this.retired && pan123Original(url) ? pan123Headers() : {}
  }
}
