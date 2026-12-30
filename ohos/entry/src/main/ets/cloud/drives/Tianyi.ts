import { contentMd5, DriveFile } from '../Files'
import { shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { FamilyRoot, FamilySpaces } from './FamilySpaces'
import { Adapter, RestoreRequest, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, query, record } from './Protocol'

const ROOT = '-11'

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
}

export class Tianyi extends Adapter {
  private spaces: FamilySpaces = new FamilySpaces('tianyi')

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
      path: '/api/open/' + path + '.action?noCache=' + Date.now() + (post ? '' : '&' + query(params)),
      tianyiCookie, body: jsonBody ? JSON.stringify(jsonBody) : post ? query(params) : undefined, headers })
    checkTianyiResponse(data, '天翼云盘请求失败，请核对账号权限和文件状态')
    return data
  }

  async share(items: DriveFile[], pass: string, days: number): Promise<string> {
    const ids = this.shareSelection(items, pass, days)
    this.spaces.writable(items)
    if (!items.every(mutable)) throw new Error('请选择有效的天翼文件')
    const single = ids.length === 1
    const reply = single ? await this.api('share/createShareLink', {
      'fileId': ids[0], 'shareType': '3', 'expireTime': String(days)
    }) : await this.api('share/createBatchShare', {}, true, {
      'fileIdList': ids, 'shareType': 3, 'expireTime': days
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
    })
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
        return { id, name: field(row, ['remarkName', 'familyName']) || '家庭云' }
      })
      return this.spaces.publish(version, roots)
    }
    const scope = this.spaces.locate(parent, true)
    const listing = new Listing()
    for (let i = 1; i <= 200; i++) {
      const params: Fields = {
        'folderId': scope ? scope.id : parent === '0' ? ROOT : parent, 'pageNum': String(i), 'pageSize': '60',
        'iconOption': '5', 'orderBy': 'lastOpTime', 'descending': 'true', 'mediaType': '0'
      }
      if (scope) params['familyId'] = scope.family
      const result = scope ? await this.family('file/listFiles', params) : await this.api('file/listFiles', params)
      const data = record(result['fileListAO'])
      const before = listing.files.length
      const total = data['count'] === undefined ? undefined : Number(data['count'])
      if (total !== undefined && (!Number.isInteger(total) || total < 0)) throw new Error('天翼目录数量无效')
      for (const key of ['folderList', 'fileList']) {
        for (const row of dataRows(data[key] ?? [])) {
          if (scope && row['familyId'] && field(row, ['familyId']) !== scope.family) throw new Error('天翼家庭空间已变化')
          const size = field(row, ['size', 'fileSize'])
          if (key === 'fileList' && !/^\d+$/.test(size)) throw new Error('天翼未返回完整文件信息')
          listing.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']), key === 'folderList',
            size, field(row, ['lastOpTime', 'createDate']), thumbnail(this.login.platform, row))
          // The API's md5 is for the original. Never use an ETag, thumbnail
          // digest, shared folder or family-cloud record as a copy source.
          const file = listing.files[listing.files.length - 1]
          const md5 = row['md5']
          if (!scope && !file.folder && file.bytes > 0 && typeof md5 === 'string' &&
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
      if (total === undefined ? count < 60 : listing.files.length >= total) return this.spaces.children(listing.files, scope)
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
    const scope = this.spaces.locate(item.id, false, item)
    const result = scope ? await this.family('file/getFileDownloadUrl', {
      'fileId': scope.id, 'familyId': scope.family, 'type': '1'
    }) : await this.api('file/getFileDownloadUrl', { 'fileId': item.id })
    if (result['fileId'] && field(result, ['fileId']) !== (scope?.id ?? item.id)) throw new Error('天翼云盘文件信息已变化')
    return checkLink(field(result, ['fileDownloadUrl']).replace(/&amp;/g, '&')
      .replace(/^http:\/\/download\.cloud\.189\.cn\//i, 'https://download.cloud.189.cn/'))
  }
}
