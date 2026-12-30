import { publicAllowed } from '../ContentLinks'
import { contentMd5, DriveFile, exactLength } from '../Files'
import { shareDuration, ShareOptions, shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { FamilyRoot, FamilySpaces } from './FamilySpaces'
import { Adapter, RestoreRequest, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, query, record } from './Protocol'

const ROOT = '-11'
const skyDenied = '天翼未授权下载或文件已变化，请刷新目录'
const skyLimit = '天翼当前文件超出下载大小限制，请稍后重试或在官网查看'
export const tianyiWebAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'
export const tianyiMobileAgent = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36'

// Keep signed query bytes intact. Only the documented default-port CDN has
// an HTTPS equivalent for legacy HTTP responses.
export function tianyiAddress(value: string): string {
  const url = checkLink(value.replace(/&amp;/g, '&')
    .replace(/^http:\/\/download\.cloud\.189\.cn\//i, 'https://download.cloud.189.cn/'))
  const host = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\//i.exec(url)?.[1]?.toLowerCase() ?? ''
  if (!/\.[a-z]{2,24}$/.test(host) || /\.(?:local|localhost|internal|home|lan|arpa|invalid)$/.test(host) ||
    !host.split('.').every((part: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part)) ||
    url.length > 8192 || /[#\x7f]/.test(url)) throw new Error(skyDenied)
  let decoded = ''
  try { decoded = decodeURIComponent(url) } catch { throw new Error(skyDenied) }
  if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|appToken|access_?token|refresh_?token|password|LOGIN_USER|JSESSIONID|sessionKey|accessCode)=/i.test(decoded)) {
    throw new Error(skyDenied)
  }
  return url
}

function skyError(data: Json, accepted: string[]): boolean {
  let found = false
  for (const key of ['errorCode', 'res_code', 'code']) {
    const code = field(data, [key])
    if (data[key] !== undefined && !code) return false
    if (['', '0', 'success'].includes(code.toLowerCase())) continue
    if (!accepted.includes(code)) return false
    found = true
  }
  return found && publicAllowed(data) && !data['fileDownloadUrl'] && !data['normal']
}

export function tianyiTokenExpired(data: Json): boolean {
  return skyError(data, ['InvalidAccessToken', 'AccessTokenHasExpired', 'AccessTokenHasExired'])
}

function skyDownloadAllowed(row: Json): boolean {
  return publicAllowed(row) && (row['downloadBlocked'] === undefined ||
    ['false', '0'].includes(String(row['downloadBlocked']).toLowerCase()))
}

function skyIdentity(data: Json, file: DriveFile, id: string, share: string = '', family: string = ''): void {
  if (!skyDownloadAllowed(data) || (data['fileId'] !== undefined && field(data, ['fileId']) !== id) ||
    (data['fileName'] !== undefined && data['fileName'] !== file.name) ||
    (data['shareId'] !== undefined && field(data, ['shareId']) !== (share || '0')) ||
    (data['familyId'] !== undefined && field(data, ['familyId']) !== (family || '0')) ||
    (data['isFolder'] !== undefined && !['false', '0'].includes(String(data['isFolder']))) ||
    ['size', 'fileSize'].some((key: string) => data[key] !== undefined && exactLength(data[key]) !== file.bytes)) {
    throw new Error(skyDenied)
  }
}

function mutable(file: DriveFile): boolean {
  return !!file.id && file.id !== ROOT &&
    !(file.folder && ['0', '-10', '-12', '-13', '-14', '-15', '-16'].includes(file.id))
}

function checkTianyiResponse(data: Json, failure: string): void {
  // The first non-success code is authoritative, including permission errors.
  for (const key of ['errorCode', 'res_code', 'code']) {
    const code = field(data, [key])
    if (['', '0', 'success'].includes(code.toLowerCase())) continue
    if (['401', 'UserNotLogin', 'InvalidSessionKey', 'CommonInvalidSessionKey', 'SafeAccessLoginTimeout',
      'InvalidAccessToken', 'AccessTokenHasExpired', 'AccessTokenHasExired'].includes(code)) {
      throw new Error('登录已过期，请重新登录')
    }
    throw new Error(failure)
  }
  if (data['success'] !== undefined && !['true', '1'].includes(String(data['success']))) throw new Error(failure)
}

export class Tianyi extends Adapter {
  private spaces: FamilySpaces = new FamilySpaces('tianyi')
  private mobileUrl: string = ''

  private async family(path: string, params: Fields): Promise<Json> {
    const args = query(params)
    const data = await this.http.send({ method: 'GET', headers: {},
      path: '/open/family/' + path + '.action' + (args ? '?' + args : '') })
    checkTianyiResponse(data, '天翼家庭云暂不可用，请重新选择空间')
    if (data['success'] === false || data['familyId'] && params['familyId'] &&
      field(data, ['familyId']) !== params['familyId']) throw new Error('天翼家庭空间已变化，请重新选择')
    return data
  }

  private async api(path: string, params: Fields, post: boolean = false, jsonBody?: Json, tianyiCookie?: string): Promise<Json> {
    const headers: Fields = { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' }
    if (post) headers['Content-Type'] = jsonBody ? 'application/json; charset=utf-8' :
      'application/x-www-form-urlencoded; charset=utf-8'
    const data = await this.http.send({ method: post ? 'POST' : 'GET',
      path: (path.startsWith('portal/') ? '/api/' : '/api/open/') + path + '.action?noCache=' + Date.now() +
        (post ? '' : '&' + query(params)),
      tianyiCookie, body: jsonBody ? JSON.stringify(jsonBody) : post ? query(params) : undefined, headers })
    checkTianyiResponse(data, '天翼云盘请求失败，请核对账号权限和文件状态')
    return data
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    const ids = this.shareSelection(items, pass, days, options)
    this.spaces.writable(items)
    if (!items.every(mutable)) throw new Error('请选择有效的天翼文件')
    const single = ids.length === 1
    const period = shareDuration('tianyi', days)
    const reply = single ? await this.api('share/createShareLink', {
      'fileId': ids[0], 'shareType': '3', 'expireTime': String(period)
    }) : await this.api('share/createBatchShare', {}, true, {
      'fileIdList': ids, 'shareType': 3, 'expireTime': period
    })
    const rows = single ? dataRows(reply['shareLinkList']) : [record(reply['data'])]
    if (rows.length !== 1) throw new Error('天翼分享结果未确认，请到官网核对')
    const row = rows[0]
    return shareReceipt('tianyi', pass, days, {
      url: field(row, ['url']), password: row['accessCode'], period: row['expireTime'],
      invalid: reply['success'] === false || row['success'] === false ||
        (row['shareType'] !== undefined && field(row, ['shareType']) !== '3') ||
        (single && row['fileId'] !== undefined && field(row, ['fileId']) !== ids[0]) ||
        wrongShareItems(ids, row['fileIdList'])
    }, options)
  }

  async identify(): Promise<string> {
    const info = await this.api('user/getUserInfoForPortal', {})
    return field(info, ['userId'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const info = await this.api('portal/getUserSizeInfo', { 'needClassification': 'true' })
    const data = record(info['cloudCapacityInfo'])
    return capacityOf(field(data, ['usedSize']), field(data, ['totalSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    if (parent === '@spaces') {
      const version = this.spaces.begin()
      const info = await this.family('manage/getFamilyList', {})
      const roots = dataRows(info['familyInfoResp']).map((row: Json): FamilyRoot => {
        const id = field(row, ['familyId'])
        if (!/^[1-9]\d{0,31}$/.test(id)) throw new Error('天翼家庭云编号无效')
        return { id, name: field(row, ['remarkName', 'familyName']) || '家庭云',
          downloadBlocked: !skyDownloadAllowed(info) || !skyDownloadAllowed(row) }
      })
      return this.spaces.publish(version, roots)
    }
    const scope = this.spaces.locate(parent, true)
    const reading = this.spaces.beginListing(scope)
    let denied = false
    const listing = new Listing()
    for (let i = 1; i <= 200; i++) {
      const params: Fields = {
        'folderId': scope ? scope.id : parent === '0' ? ROOT : parent, 'pageNum': String(i), 'pageSize': '60',
        'iconOption': '5', 'orderBy': 'lastOpTime', 'descending': 'true', 'mediaType': '0'
      }
      if (scope) params['familyId'] = scope.family
      const result = scope ? await this.family('file/listFiles', params) : await this.api('file/listFiles', params)
      const data = record(result['fileListAO'])
      const restricted = !skyDownloadAllowed(result) || !skyDownloadAllowed(data)
      if (scope && restricted) denied = true
      const before = listing.files.length
      const total = data['count'] === undefined ? undefined : Number(data['count'])
      if (total !== undefined && (!Number.isInteger(total) || total < 0)) throw new Error('天翼目录数量无效')
      for (const key of ['folderList', 'fileList']) {
        for (const row of dataRows(data[key] ?? [])) {
          if (scope && row['familyId'] && field(row, ['familyId']) !== scope.family) throw new Error('天翼家庭空间已变化')
          const size = field(row, ['size', 'fileSize'])
          if (key === 'fileList' && exactLength(size) === undefined) throw new Error('天翼未返回完整文件信息')
          listing.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']), key === 'folderList',
            size, field(row, ['lastOpTime', 'createDate']), thumbnail(this.login.platform, row))
          // The API's md5 is for the original. Never use an ETag, thumbnail
          // digest, shared folder or family-cloud record as a copy source.
          const file = listing.files[listing.files.length - 1]
          if ((scope || !file.folder) && (restricted || !skyDownloadAllowed(row))) file.downloadBlocked = true
          const md5 = row['md5']
          if (!scope && !file.folder && !file.downloadBlocked && file.bytes > 0 && typeof md5 === 'string' &&
            !row['readOnly'] && !row['downloadBlocked'] && (!row['familyId'] || String(row['familyId']) === '0') &&
            (row['parentFolderId'] === undefined || field(row, ['parentFolderId']) === params['folderId']) &&
            (row['fileId'] === undefined || field(row, ['fileId']) === file.id) &&
            (row['fileName'] === undefined || row['fileName'] === file.name) &&
            (row['fileSize'] === undefined || field(row, ['fileSize']) === size)) {
            const digest = contentMd5(md5)
            if (digest && (row['fileMd5'] === undefined || contentMd5(row['fileMd5'] as string) === digest)) {
              file.md5 = digest
            }
          }
        }
      }
      const count = listing.files.length - before
      if (!count && total !== listing.files.length) throw new Error('天翼文件列表不完整')
      if (total !== undefined && listing.files.length > total) throw new Error('天翼云盘目录数量不一致')
      if (total === undefined ? count < 60 : listing.files.length >= total) {
        return this.spaces.children(listing.files, scope, '', denied, reading)
      }
    }
    throw new Error('目录过大，请分目录打开')
  }

  async uploadFolder(parent: string, name: string): Promise<string> {
    this.spaces.writable([], parent)
    const dest = parent === '0' ? ROOT : parent
    const data = await this.api('file/createFolder', { 'parentFolderId': dest, 'folderName': name }, true)
    const id = field(data, ['id', 'fileId'])
    if (!id || id === dest || id === ROOT || field(data, ['name', 'fileName']) !== name ||
      (data['parentFolderId'] !== undefined && field(data, ['parentFolderId']) !== dest)) {
      throw new Error('天翼未确认新建目录，请刷新核对')
    }
    return id
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      await this.uploadFolder(parent, name)
      return
    }
    this.spaces.writable([target], parent)
    if (!mutable(target)) throw new Error('天翼系统目录无法修改')
    const result = target.folder ?
      await this.api('file/renameFolder', { 'folderId': target.id, 'destFolderName': name }, true) :
      await this.api('file/renameFile', { 'fileId': target.id, 'destFileName': name }, true)
    if (field(result, ['res_code']) !== '0' &&
      (field(result, ['id']) !== target.id || field(result, ['name']) !== name)) throw new Error('天翼未确认重命名')
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    await this.batch(items, destination)
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const items = request.items
    if (this.login.platform !== 'tianyi' || request.platform !== 'tianyi' || !/^[1-9]\d{0,31}$/.test(request.shareId) ||
      !/^[a-zA-Z0-9_-]{0,32}$/.test(request.code) || !/^(0|[1-9]\d{0,31})$/.test(destination) ||
      !items.length || items.length > 100 || items.some((item: DriveFile) => !/^[1-9]\d{0,31}$/.test(item.id) ||
        !item.name || item.restoreBlocked || item.space || item.readOnly) ||
      new Set(items.map((item: DriveFile) => item.id)).size !== items.length) throw new Error('天翼转存信息无效')
    await this.batch(items, destination, request)
    return []
  }

  private async batch(items: DriveFile[], destination?: string, share?: RestoreRequest): Promise<void> {
    this.spaces.writable(items, destination)
    if (!items.length) throw new Error('请选择天翼云盘文件或目录')
    if (new Set(items.map((item: DriveFile) => item.id)).size !== items.length) throw new Error('所选天翼文件重复')
    if (!items.every(mutable)) throw new Error('天翼系统目录无法修改')
    const type = share ? 'SHARE_SAVE' : destination ? 'MOVE' : 'DELETE'
    const files = items.map((item: DriveFile): Json => ({
      'fileId': item.id, 'fileName': item.name, 'isFolder': item.folder ? 1 : 0
    }))
    const args: Fields = { 'type': type, 'taskInfos': JSON.stringify(files) }
    if (destination) args['targetFolderId'] = destination === '0' ? ROOT : destination
    let shareCookie: string | undefined = undefined
    if (share) {
      args['shareId'] = share.shareId
      args['copyType'] = '1'
      if (share.code) shareCookie = 'share_' + share.shareId + '=' + share.code
    }
    const created = await this.api('batch/createBatchTask', args, true, undefined, shareCookie)
    const task = field(created, ['taskId'])
    if (!task) throw new Error('天翼未确认操作，请刷新后核对')
    for (let i = 0; i < 30; i++) {
      const data = await this.api('batch/checkBatchTask', { 'taskId': task, 'type': type }, true)
      if ((data['taskId'] !== undefined && field(data, ['taskId']) !== task) ||
        (data['failedCount'] !== undefined && !/^\d+$/.test(field(data, ['failedCount'])))) {
        throw new Error('天翼任务结果无效，请刷新核对')
      }
      const status = Number(field(data, ['taskStatus']))
      if (status === 2) throw new Error('目标目录存在同名文件')
      if (![1, 3, 4].includes(status) || Number(data['failedCount'] ?? 0) !== 0) {
        throw new Error('天翼操作未全部成功，请刷新核对')
      }
      if (status === 4) {
        const count = Number(data['subTaskCount'] ?? items.length)
        const done = Number(data['successedCount'])
        if (/^0+$/.test(field(data, ['failedCount'])) && Number.isSafeInteger(done) && Number.isSafeInteger(count) &&
          done >= items.length && count > 0 && done >= count) return
        throw new Error('天翼未确认所有文件处理完成')
      }
      await new Promise<void>((resolve) => setTimeout(resolve, 800))
    }
    throw new Error('天翼仍在处理，请稍后刷新，勿重复提交')
  }

  async direct(item: DriveFile): Promise<string> {
    this.mobileUrl = ''
    if (item.folder || item.downloadBlocked) throw new Error(skyDenied)
    const scope = this.spaces.locate(item.id, false, item)
    if (!scope) return this.original(item)
    const result = await this.family('file/getFileDownloadUrl', {
      'fileId': scope.id, 'familyId': scope.family, 'type': '1'
    })
    this.spaces.locate(item.id, false, item)
    skyIdentity(result, item, scope.id, '', scope.family)
    return tianyiAddress(field(result, ['fileDownloadUrl']))
  }

  async shareDownload(item: DriveFile, share: string, pass: string, folder: boolean): Promise<string> {
    this.mobileUrl = ''
    if (this.login.platform !== 'tianyi' || !this.login.cookie || !this.login.access ||
      !/^[1-9]\d{0,31}$/.test(share) || item.grant !== share || !/^[a-zA-Z0-9_-]{0,32}$/.test(pass) ||
      item.folder || item.downloadBlocked || item.readOnly || item.space) throw new Error(skyDenied)
    return this.original(item, share, pass, folder)
  }

  private async original(item: DriveFile, share: string = '', pass: string = '', folder: boolean = false): Promise<string> {
    if (!/^[1-9]\d{0,31}$/.test(item.id)) throw new Error(skyDenied)
    const args: Fields = { 'fileId': item.id }
    if (share) {
      args['dt'] = '1'
      args['shareId'] = share
    }
    const cookie = pass ? 'share_' + share + '=' + pass : undefined
    const params = query(args)
    const web = await this.http.send({ method: 'GET', tianyiCookie: cookie,
      path: '/api/open/file/getFileDownloadUrl.action?noCache=' + Date.now() + '&' + params,
      headers: { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' } })
    skyIdentity(web, item, item.id, share)
    if (!skyError(web, ['FileTooLarge'])) {
      checkTianyiResponse(web, skyDenied)
      return tianyiAddress(field(web, ['fileDownloadUrl']))
    }
    // The official H5 client uses the same account's read-only token as
    // family cloud. Neither the login cookie nor the share password goes there.
    for (let attempt = 0; attempt < 2; attempt++) {
      const data = await this.http.send({ method: 'GET', headers: {},
        path: '/open/file/getFileDownloadUrl.action?' + params })
      skyIdentity(data, item, item.id, share)
      if (attempt === 0 && tianyiTokenExpired(data)) continue
      if (skyError(data, ['FileTooLarge'])) break
      checkTianyiResponse(data, skyDenied)
      this.mobileUrl = tianyiAddress(field(data, ['fileDownloadUrl']))
      return this.mobileUrl
    }
    // Only a full, length-verified original can be downloaded. Ignore every
    // transcode, including a playable rendition returned beside "normal".
    if (!this.http.probeTianyi || !/\.(?:mp4|mkv|avi|mov|flv|ts|m4v|webm|wmv)$/i.test(item.name) ||
      item.exactBytes === false || !Number.isSafeInteger(item.bytes) || item.bytes <= 0) throw new Error(skyLimit)
    const request: Fields = { 'fileId': item.id, 'type': share ? '4' : '2' }
    if (share) request['shareId'] = share
    if (share && folder) request['dt'] = '1'
    const video = await this.api('portal/getNewVlcVideoPlayUrl', request, false, undefined, cookie)
    skyIdentity(video, item, item.id, share)
    if (!video['normal']) throw new Error(skyLimit)
    const normal = record(video['normal'])
    checkTianyiResponse(normal, skyLimit)
    skyIdentity(normal, item, item.id, share)
    const raw = field(normal, ['url'])
    if (!raw || /\.(?:m3u8|mpd)(?:[?#]|$)/i.test(raw)) throw new Error(skyLimit)
    const url = tianyiAddress(raw)
    await this.http.probeTianyi(url, item.bytes)
    return url
  }

  downloadHeaders(url: string): Fields {
    const mobile = !!url && url === this.mobileUrl
    return { 'User-Agent': mobile ? tianyiMobileAgent : tianyiWebAgent,
      'Referer': mobile ? 'https://h5.cloud.189.cn/' : 'https://cloud.189.cn/' }
  }
}
