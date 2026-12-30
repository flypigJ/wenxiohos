import { util } from '@kit.ArkTS'
import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit'
import { DriveFile } from '../Files'
import { packShare } from '../ShareCodec'
import { RestoreRequest } from './Protocol'
import { checkRestoreSelection, RestoreTransport, restoreFlags } from './RestoreTransport'
import { shareName, ShareOptions, shareReceipt } from '../ShareCapabilities'
import { publicAllowed } from '../ContentLinks'
import { FamilyEntry, FamilyRoot, FamilySpaces } from './FamilySpaces'
import { cookieValue } from './Session'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

function bytes(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
}

// Personal and family APIs can place a restriction on the envelope, a
// nested result, or the individual row. A URL never overrides a denial.
function mobileDownloadAllowed(data: Json): boolean {
  const allowed = (row: Json): boolean => publicAllowed(row) && row['success'] !== false &&
    (row['downloadBlocked'] === undefined || ['false', '0'].includes(String(row['downloadBlocked']).toLowerCase()))
  const inner = data['result']
  return allowed(data) && (!inner || typeof inner !== 'object' || Array.isArray(inner) || allowed(record(inner)))
}

function auth(cookie: string): string {
  const header = cookieValue(cookie, 'authorization')
  if (header) return header
  const token = cookieValue(cookie, 'auth_token')
  const base64 = new util.Base64Helper()
  const number = util.TextDecoder.create('utf-8').decodeToString(
    base64.decodeSync(cookieValue(cookie, 'ORCHES-I-ACCOUNT-ENCRYPT')))
  if (!token || !/^\+?\d{6,20}$/.test(number)) throw new Error('请在移动云盘完成登录')
  return 'Basic ' + base64.encodeToStringSync(bytes('pc:' + number + ':' + token))
}

async function md5(value: string): Promise<string> {
  const md = crypto.createMd('MD5')
  await md.update({ data: bytes(value) })
  const result = (await md.digest()).data
  let text = ''
  for (const b of result) text += b.toString(16).padStart(2, '0')
  return text
}

async function signature(body: string): Promise<string> {
  const now = new Date()
  const time = new Date(now.getTime() - now.getTimezoneOffset() * 60000).toISOString().slice(0, 19).replace('T', ' ')
  const random = util.generateRandomUUID(true).replace(/-/g, '').slice(0, 16)
  const ordered = encodeURIComponent(body).split('').sort().join('')
  const digest = await md5(new util.Base64Helper().encodeToStringSync(bytes(ordered)))
  const value = await md5(digest + await md5(time + ':' + random))
  return time + ',' + random + ',' + value.toUpperCase()
}

// Command lookup, family downloads and share saves use the same account
// field. Never infer it from user-supplied command text or a family ID.
export function mobileAccount(cookie: string): string {
  try {
    const header = auth(cookie)
    if (/^Basic [A-Za-z0-9+/]+={0,2}$/.test(header)) {
      const raw = new util.Base64Helper().decodeSync(header.slice(6))
      const account = util.TextDecoder.create('utf-8').decodeToString(raw).split(':')[1]
      if (account && /^[+a-zA-Z0-9_.@-]{1,128}$/.test(account)) return account
    }
  } catch {}
  throw new Error('移动云盘缺少必要的账号信息，请在官网确认授权')
}

export async function mobileCommandHeaders(cookie: string, plain: string): Promise<Fields> {
  const authorization = auth(cookie)
  if (!/^Basic [A-Za-z0-9+/]+={0,2}$/.test(authorization)) throw new Error('请先登录网盘')
  return { 'Authorization': authorization, 'mcloud-sign': await signature(plain) }
}

export function mobileLoginExpired(code: string): boolean {
  return ['401', '1809111401', '200000401', '200000413', '1909011501', '200050432',
    '1010010002', '200000415', '04000005', '01000003', '01000002', '04510001'].includes(code)
}

function mobileSaveId(value: string): boolean {
  return /^[a-zA-Z0-9_-]{1,256}$/.test(value) && !['0', 'root', 'undefined', 'null'].includes(value)
}

function mobileSaveData(data: Json): Json {
  for (const key of ['getOutLinkInfoResp', 'getOutLinkGeneralResp', 'getOutLinkRes']) {
    if (data[key] === undefined) continue
    const reply = record(data[key])
    restoreFlags(reply, true)
    return reply
  }
  return data
}

function mobileSaveResult(data: Json, files: string[], folders: string[], order: string[]): string[] {
  const results = new Map<string, string>()
  const seen = new Set<string>()
  for (const key of ['contentList', 'catalogList']) {
    if (!data[key]) continue
    const receipt = record(data[key])
    restoreFlags(receipt, true)
    for (const row of dataRows(receipt['idRspInfo'])) {
      const source = field(row, ['srcId'])
      const target = field(row, ['rstId'])
      const expected = key === 'contentList' ? files : folders
      restoreFlags(row, true)
      if (!expected.includes(source) || results.has(source) || !mobileSaveId(target) || seen.has(target) ||
        !['0', '0000'].includes(field(row, ['reason']))) {
        throw new Error('移动云盘部分文件转存失败，请刷新目标目录确认')
      }
      results.set(source, target)
      seen.add(target)
    }
  }
  // Folder IDs may be omitted by this API. The caller must then confirm a
  // unique new folder at the destination. Every file needs its own receipt.
  if (files.some((id: string) => !results.has(id))) throw new Error('移动云盘未确认所选文件，请刷新目标目录')
  return order.map((id: string) => results.get(id) ?? '')
}

export class Mobile extends Adapter {
  private restoring?: RestoreTransport
  private retired: boolean = false

  close(): void {
    this.retired = true
    this.restoring?.close()
    super.close()
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    if (this.retired || this.restoring) throw new Error('请核对当前转存任务')
    this.spaces.writable([], destination)
    checkRestoreSelection(request, 'c139')
    if (!mobileSaveId(request.shareId) || (destination !== '0' && !mobileSaveId(destination))) {
      throw new Error('请使用移动云盘正式分享链接并选择个人盘目录')
    }
    const order = request.items.map((item: DriveFile) => item.id)
    if (order.some((id: string) => !mobileSaveId(id))) throw new Error('移动云盘分享文件标识无效')
    const files = request.items.filter((item: DriveFile) => !item.folder).map((item: DriveFile) => item.id)
    const folders = request.items.filter((item: DriveFile) => item.folder).map((item: DriveFile) => item.id)
    const account = this.familyIdentity(true)
    const msisdn = field(account, ['account'])
    const authorization = auth(this.login.access)
    const info: Json = { 'contentInfoList': files.map((id: string) => '/' + id), 'catalogInfoList': folders,
      'newCatalogID': destination === '0' ? 'root' : destination, 'linkID': request.shareId,
      'newCatalogName': '文析助手转存', 'needPassword': true }
    const create: Json = { 'msisdn': msisdn, 'ownerAccount': '', 'taskType': 1, 'taskInfo': info,
      'linkID': request.shareId, 'needPassword': true }
    const port = new RestoreTransport(this.login)
    this.restoring = port
    try {
      const plain = JSON.stringify({ 'createOuterLinkBatchOprTaskReq': create, 'commonAccountInfo': account } as Json)
      const created = await port.mobile(authorization, await signature(plain), await packShare(plain, true), true)
      const nested = field(mobileSaveData(created), ['taskID'])
      const outer = field(created, ['taskID'])
      const task = nested || outer
      if (!mobileSaveId(task) || (nested && outer && nested !== outer)) throw new Error('移动云盘未返回有效任务 ID，请刷新目标目录')
      const lookup: Json = { 'taskID': task, 'msisdn': msisdn, 'commonAccountInfo': account }
      const body = JSON.stringify({ 'queryBatchOprTaskDetailReq': lookup } as Json)
      for (let attempt = 0; attempt < 40; attempt++) {
        port.check()
        if (attempt) await new Promise<void>((resolve) => setTimeout(resolve, 800))
        const raw = await port.mobile(authorization, await signature(body), await packShare(body, true), false)
        const data = mobileSaveData(raw)
        const result = record(data['batchOprTask'])
        restoreFlags(result, true)
        for (const row of [raw, data, result]) {
          if ((row['taskID'] !== undefined && field(row, ['taskID']) !== task) ||
            (row['taskId'] !== undefined && field(row, ['taskId']) !== task)) throw new Error('移动云盘返回其他任务')
        }
        const status = field(result, ['taskStatus']).toLowerCase()
        const hasProgress = result['progress'] !== undefined
        const progress = Number(field(result, ['progress']))
        if (!Number.isFinite(progress) || progress < 0 || progress > 100 ||
          ['3', '4', '5', 'failed', 'error', 'cancelled', 'canceled'].includes(status)) {
          throw new Error('移动云盘转存任务失败，请刷新目标目录')
        }
        if ((status === '2' && progress === 100) ||
          (['succeed', 'success'].includes(status) && (!hasProgress || progress === 100))) {
          return mobileSaveResult(data, files, folders, order)
        }
      }
      throw new Error('移动云盘转存任务超时，请刷新目标目录确认')
    } finally {
      port.close()
      this.restoring = undefined
    }
  }

  private spaces: FamilySpaces = new FamilySpaces('c139')

  private async api(action: string, params: Json, quota: boolean = false, family: boolean = false): Promise<Json> {
    const creating = action === 'outlink/v1.0/getOutLink'
    const body = JSON.stringify(params)
    const headers: Fields = { 'Authorization': auth(this.login.access), 'mcloud-sign': await signature(body),
      'x-yun-channel-source': '10000034', 'x-yun-app-channel': '10000034', 'x-huawei-channelSrc': '10000034',
      'mcloud-version': '7.17.9', 'mcloud-client': '10701', 'mcloud-channel': '1000101', 'mcloud-route': '001',
      'x-yun-module-type': '100', 'x-yun-api-version': 'v1', 'x-yun-svc-type': '1', 'x-SvcType': '1',
      'caller': 'web', 'x-inner-ntwk': '2', 'CMS-DEVICE': 'default', 'x-m4c-src': '10002', 'x-m4c-caller': 'PC',
      'INNER-HCY-ROUTER-HTTPS': '1' }
    if (family) {
      headers['x-huawei-channelSrc'] = '10230043'
      headers['x-yun-svc-type'] = '2'
      headers['x-SvcType'] = '2'
      if (record(params['commonAccountInfo'])['userDomainId']) headers['mcloud-userid-flag'] = '1'
    }
    if (quota || family || creating) {
      headers['Cookie'] = this.login.access
      const key = cookieValue(this.login.access, 'skey')
      if (key) headers['mcloud-skey'] = key
    }
    const base = creating ? '/orchestration/personalCloud-rebuild/' :
      family ? '/orchestration/familyCloud-rebuild/' : quota ? '/user/disk/' : '/hcy/'
    const reply = await this.http.send({ method: 'POST', path: base + action, body, headers })
    const code = field(reply, ['resultCode', 'code'])
    if (mobileLoginExpired(code)) throw new Error('移动云盘登录已过期，请重新登录')
    if (quota && action === 'quota/detail' && code === '04000013' && Object.keys(reply).length === 1) return {}
    if (reply['success'] === false || !['', '0', '0000', '200'].includes(code)) throw new Error('移动云盘拒绝操作')
    const data = record(reply['data'])
    if ((action === 'file/list' || action === 'content/v1.2/queryContentList' ||
      action === 'cloudManage/v1.0/queryFamilyCloud') && !mobileDownloadAllowed(reply)) {
      data['CanDownload'] = false
    }
    if ((action === 'file/getDownloadUrl' || action === 'content/v1.0/getFileDownLoadURL') &&
      (!mobileDownloadAllowed(reply) || !mobileDownloadAllowed(data) || data['error'])) {
      throw new Error('移动云盘不允许下载此文件')
    }
    return data
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    this.shareSelection(items, pass, days, options)
    this.spaces.writable(items)
    const req: Json = { 'subLinkType': 0, 'encrypt': 1, 'pubType': 1, 'dedicatedName': shareName(items, options?.title),
      'coIDLst': items.filter((item: DriveFile) => !item.folder).map((item: DriveFile) => item.id),
      'caIDLst': items.filter((item: DriveFile) => item.folder).map((item: DriveFile) => item.id),
      'periodUnit': 1, 'viewerLst': new Array<string>(),
      'extInfo': { 'isWatermark': 0, 'shareChannel': '3001' } as Json, 'commonAccountInfo': this.familyIdentity(true) }
    if (days !== 0) req['period'] = days
    const data = await this.api('outlink/v1.0/getOutLink', { 'getOutLinkReq': req })
    const result = data['getOutLinkRes'] ? record(data['getOutLinkRes']) : data
    const rows = dataRows(result['getOutLinkResSet'])
    if (rows.length !== 1) throw new Error('移动云盘分享结果未确认，请到官网核对')
    const row = rows[0]
    return shareReceipt('c139', pass, days, {
      url: field(row, ['linkUrl', 'shareUrl']), password: row['passwd'], period: row['period'],
      invalid: result['success'] === false || row['success'] === false ||
        !['', '0', '0000', '200'].includes(field(result, ['resultCode', 'code'])) ||
        !['', '0', '0000', '200'].includes(field(row, ['resultCode', 'code'])) ||
        (row['encrypt'] !== undefined && field(row, ['encrypt']) !== '1') ||
        (row['periodUnit'] !== undefined && field(row, ['periodUnit']) !== '1')
    }, options)
  }

  async capacity(): Promise<Capacity | undefined> {
    const id = cookieValue(this.login.access, 'ud_id') || this.login.subject
    const params: Json = { 'userDomainId': id }
    let info = await this.api('quota/detail', params, true)
    let result = this.storage(info)
    if (!result) {
      info = await this.api('getPersonalDiskInfo', params, true)
      result = this.storage(info)
    }
    return result
  }

  private storage(info: Json): Capacity | undefined {
    const data = info['diskInfo'] ? record(info['diskInfo']) : info
    const total = field(data, ['diskSize'])
    const free = field(data, ['freeDiskSize'])
    let used = field(data, ['usedSize'])
    if (free && Number(free) >= 0 && Number(free) <= Number(total)) used = String(Number(total) - Number(free))
    if (!used && Array.isArray(data['quotaList'])) {
      const rows = dataRows(data['quotaList'])
      const values = rows.map((row: Json) => field(row, ['usedSize']))
      if (values.length && values.every((n: string) => n.length > 0 && Number(n) >= 0)) {
        used = String(values.reduce((sum: number, n: string) => sum + Number(n), 0))
      }
    }
    return capacityOf(used, total, 1024 * 1024)
  }

  private familyIdentity(download: boolean): Json {
    const domain = cookieValue(this.login.access, 'ud_id')
    if (!download && domain && /^[A-Za-z0-9_-]{1,128}$/.test(domain)) {
      return { 'userDomainId': domain, 'accountType': 1 }
    }
    return { 'account': mobileAccount(this.login.access), 'accountType': 1 }
  }

  private async familyApi(action: string, args: Json): Promise<Json> {
    args['commonAccountInfo'] = this.familyIdentity(action === 'content/v1.0/getFileDownLoadURL')
    const data = await this.api(action, args, false, true)
    if (data['result'] !== undefined && data['result'] !== null) {
      const inner = record(data['result'])
      const code = field(inner, ['resultCode', 'code'])
      if (mobileLoginExpired(code)) throw new Error('移动云盘登录已过期，请重新登录')
      if (inner['success'] === false || !['', '0', '0000', '200'].includes(code)) {
        throw new Error('移动家庭云暂不可用，请重新选择空间')
      }
    }
    if (data['cloudID'] && args['cloudID'] && field(data, ['cloudID']) !== args['cloudID']) {
      throw new Error('移动家庭空间已变化，请重新选择')
    }
    return data
  }

  private total(data: Json): number | undefined {
    if (data['totalCount'] === undefined) return undefined
    const count = Number(data['totalCount'])
    if (!Number.isSafeInteger(count) || count < 0 || !/^\d+$/.test(field(data, ['totalCount']))) {
      throw new Error('移动家庭云数量无效')
    }
    return count
  }

  private async familySpaces(): Promise<DriveFile[]> {
    const version = this.spaces.begin()
    const roots: FamilyRoot[] = []
    for (let page = 1; page <= 20; page++) {
      const info: Json = { 'pageNum': page, 'pageSize': 100 }
      const data = await this.familyApi('cloudManage/v1.0/queryFamilyCloud', { 'pageInfo': info })
      const total = this.total(data)
      const groups = dataRows(data['familyCloudList'] ?? (total === 0 ? [] : undefined))
      for (const group of groups) {
        roots.push({ id: field(group, ['cloudID']), name: field(group, ['cloudName']) || '家庭云',
          downloadBlocked: !mobileDownloadAllowed(data) || !mobileDownloadAllowed(group) })
      }
      if (total !== undefined && roots.length > total) throw new Error('移动家庭云列表已变化')
      if (total === undefined ? groups.length < 100 : roots.length === total) return this.spaces.publish(version, roots)
      if (!groups.length) throw new Error('移动家庭云列表不完整')
    }
    throw new Error('移动家庭云数量过多，请在官网查看')
  }

  private checkedPath(scope: FamilyEntry, value: string): string {
    const path = value.trim().replace(/^root:\/*/, 'root:/').replace(/\/+$/, '')
    const parts = path.slice(6).split('/')
    if (!path.startsWith('root:/') || path.length > 8192 || /[\x00-\x1f\x7f\\]/.test(path) ||
      parts.some((part: string) => !part || part === '.' || part === '..') ||
      (scope.id && path !== scope.path + '/' + scope.id)) {
      throw new Error('移动家庭目录已变化，请刷新列表')
    }
    return path
  }

  private async familyFiles(scope: FamilyEntry): Promise<DriveFile[]> {
    const reading = this.spaces.beginListing(scope)
    const listing = new Listing()
    let restricted = false
    let current = ''
    for (let page = 1; page <= 100; page++) {
      const info: Json = { 'pageNum': page, 'pageSize': 100 }
      const data = await this.familyApi('content/v1.2/queryContentList', { 'catalogType': 3,
        'cloudID': scope.family, 'cloudType': 1, 'catalogID': scope.id, 'pageInfo': info,
        'contentSortType': 0, 'sortDirection': 1 })
      const path = this.checkedPath(scope, field(data, ['path']))
      if (!mobileDownloadAllowed(data)) restricted = true
      if (current && current !== path) throw new Error('移动家庭目录已变化，请刷新列表')
      current = path
      const total = this.total(data)
      const start = listing.files.length
      if (total !== 0 && !Array.isArray(data['cloudCatalogList']) && !Array.isArray(data['cloudContentList'])) {
        throw new Error('移动家庭云目录不完整')
      }
      for (const key of ['cloudCatalogList', 'cloudContentList']) {
        const dir = key === 'cloudCatalogList'
        for (const row of dataRows(data[key] ?? [])) {
          if (row['cloudID'] && field(row, ['cloudID']) !== scope.family) throw new Error('移动家庭空间已变化')
          const id = field(row, [dir ? 'catalogID' : 'contentID'])
          const size = dir ? '0' : field(row, ['contentSize'])
          if (!/^\d+$/.test(size) || !Number.isSafeInteger(Number(size))) throw new Error('移动家庭云文件大小无效')
          listing.add(id, field(row, [dir ? 'catalogName' : 'contentName']), dir, size,
            field(row, ['lastUpdateTime', 'createTime']), thumbnail(this.login.platform, row))
          if (!mobileDownloadAllowed(row)) listing.files[listing.files.length - 1].downloadBlocked = true
        }
      }
      const count = listing.files.length - start
      if (total !== undefined && listing.files.length > total) throw new Error('移动家庭云文件数量不一致')
      if (total === undefined ? count < 100 : listing.files.length === total) {
        return this.spaces.children(listing.files, scope, path, restricted, reading)
      }
      if (!count) throw new Error('移动家庭云目录不完整')
    }
    throw new Error('移动家庭云目录过大，请分目录打开')
  }

  async list(parent: string): Promise<DriveFile[]> {
    if (parent === '@spaces') return this.familySpaces()
    const scope = this.spaces.locate(parent, true)
    if (scope) return this.familyFiles(scope)
    const listing = new Listing()
    let restricted = false
    let cursor = ''
    do {
      const info: Json = { 'pageSize': 100 }
      if (cursor) info['pageCursor'] = cursor
      const data = await this.api('file/list', { 'pageInfo': info, 'orderBy': 'updated_at', 'orderDirection': 'DESC',
        'parentFileId': parent === '0' ? 'root' : parent, 'imageThumbnailStyleList': ['Small', 'Large'] })
      if (!mobileDownloadAllowed(data)) restricted = true
      for (const row of dataRows(data['items'])) {
        listing.add(field(row, ['fileId']), field(row, ['name']), row['type'] === 'folder' ||
          row['isFolder'] === true || Number(row['isFolder']) === 1, field(row, ['size']), field(row, ['updatedAt']), thumbnail(this.login.platform, row))
        if (!mobileDownloadAllowed(row)) listing.files[listing.files.length - 1].downloadBlocked = true
      }
      cursor = field(data, ['nextPageCursor'])
      if (cursor.toLowerCase() === 'null') cursor = ''
      if (cursor) listing.next(cursor)
    } while (cursor)
    if (restricted) listing.files.forEach((file: DriveFile) => { file.downloadBlocked = true })
    return this.spaces.children(listing.files)
  }

  async beginUpload(parent: string, name: string, size: number, digest: string, parts: Json[]): Promise<Json> {
    this.spaces.writable([], parent)
    if (!name || /[\/\\\x00-\x1f]/.test(name) || !Number.isSafeInteger(size) || size < 0) throw new Error('range')
    const destination = parent === '0' ? 'root' : parent
    if (!size) {
      return this.api('file/create', { 'parentFileId': destination, 'name': name, 'description': '',
        'type': 'folder', 'fileRenameMode': 'force_rename' })
    }
    if (!/^[a-f0-9]{64}$/.test(digest) || !parts.length || parts.length > 100) throw new Error('reply')
    return this.api('file/create', { 'contentHash': digest, 'contentHashAlgorithm': 'SHA256',
      'contentType': 'application/octet-stream', 'parallelUpload': false, 'partInfos': parts,
      'size': size, 'parentFileId': destination, 'name': name, 'type': 'file', 'fileRenameMode': 'auto_rename' })
  }

  async nextUpload(parent: string, fileId: string, uploadId: string, parts: Json[]): Promise<Json> {
    this.spaces.writable([], parent)
    if (!fileId || !uploadId || !parts.length || parts.length > 100) throw new Error('reply')
    return this.api('file/getUploadUrl', { 'fileId': fileId, 'uploadId': uploadId, 'partInfos': parts })
  }

  async completeUpload(parent: string, fileId: string, uploadId: string, digest: string): Promise<Json> {
    this.spaces.writable([], parent)
    if (!fileId || !uploadId || !/^[a-f0-9]{64}$/.test(digest)) throw new Error('reply')
    return this.api('file/complete', { 'contentHash': digest, 'contentHashAlgorithm': 'SHA256',
      'fileId': fileId, 'uploadId': uploadId })
  }

  async writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void> {
    this.spaces.writable(target ? [target] : [], parent)
    if (target) await this.api('file/update', { 'fileId': target.id, 'name': name })
    else {
      const dest = parent === '0' ? 'root' : parent
      const result = await this.api('file/create', { 'parentFileId': dest, 'name': name, 'description': '',
        'type': 'folder', 'fileRenameMode': 'force_rename' })
      if (!field(result, ['fileId']) || result['fileId'] === dest) throw new Error('未确认新建文件夹')
      created?.(field(result, ['fileId']))
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    this.spaces.writable(items, destination)
    const body: Json = { 'fileIds': items.map((row: DriveFile) => row.id) }
    if (destination) body['toParentFileId'] = destination === '0' ? 'root' : destination
    const data = await this.api(destination ? 'file/batchMove' : 'recyclebin/batchTrash', body)
    const id = field(data, ['taskId'])
    if (!id) throw new Error('移动云盘未返回任务编号')
    for (let i = 0; i < 30; i++) {
      const result = await this.api('task/get', { 'taskId': id })
      const task = record(result['taskInfo'])
      const status = field(task, ['status']).toLowerCase()
      if (['failed', 'error', 'cancelled', '3', '4'].includes(status) ||
        dataRows(result['batchFileResults'] ?? []).some((row: Json) => !['', '0', '0000'].includes(field(row, ['errCode'])))) {
        throw new Error('移动云盘操作未全部完成，请刷新核对')
      }
      if (Number(task['progress']) >= 100 || ['success', 'succeed', 'completed', 'done', '2'].includes(status)) return
      await new Promise<void>((resolve) => setTimeout(resolve, 800))
    }
    throw new Error('移动云盘仍在处理，请稍后刷新')
  }

  async direct(item: DriveFile): Promise<string> {
    if (item.folder || item.downloadBlocked) throw new Error('请选择可下载的文件')
    const scope = this.spaces.locate(item.id, false, item)
    const data = scope ? await this.familyApi('content/v1.0/getFileDownLoadURL', { 'catalogType': 3,
      'cloudID': scope.family, 'cloudType': 1, 'contentID': scope.id, 'path': scope.path }) :
      await this.api('file/getDownloadUrl', { 'fileId': item.id })
    if (scope && this.spaces.locate(item.id, false, item) !== scope) throw new Error('移动家庭空间已变化')
    const id = scope ? 'contentID' : 'fileId'
    const size = scope ? 'contentSize' : 'size'
    if ((data[id] !== undefined && field(data, [id]) !== (scope?.id ?? item.id)) ||
      (item.bytes > 0 && data[size] !== undefined && field(data, [size]) !== String(item.bytes))) {
      throw new Error(scope ? '移动家庭云文件已变化' : '移动云盘文件已变化，请刷新后再下载')
    }
    return checkLink(field(data, [scope ? 'downloadURL' : 'downloadUrl', 'url']))
  }

  downloadHeaders(_url: string): Fields {
    return { 'Referer': 'https://yun.139.com/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36' }
  }
}
