import { contentMd5, DriveFile } from '../Files'
import { publicAllowed } from '../ContentLinks'
import { shareName, ShareOptions, shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, RestoreRequest, checkLink, dataRows, field, record } from './Protocol'

function duckResult(row: Json): void {
  if (row['error'] || (row['success'] !== undefined && !['true', '1'].includes(String(row['success']))) ||
    ['code', 'errorCode', 'error_code', 'errno'].some((key: string) => row[key] !== undefined && field(row, [key]) !== '0') ||
    (row['status'] !== undefined && !['0', '1', '2'].includes(field(row, ['status'])))) {
    throw new Error('光鸭未完成转存，请检查容量或分享状态')
  }
}

function checkDuckLogin(row: Json): void {
  if (row['error'] === 'unauthenticated' || (!row['error'] && field(row, ['code']) === '401')) {
    throw new Error('光鸭登录已过期，请重新登录')
  }
}

function duckRestoreId(value: string): boolean {
  return /^[a-zA-Z0-9_-]{1,256}$/.test(value) && !['0', 'null', 'undefined'].includes(value)
}

function duckParentMatches(row: Json, parent: string): boolean {
  for (const key of ['parentId', 'parentFileId', 'parent_id', 'parent_file_id']) {
    if (row[key] === undefined || (parent === '0' && row[key] === '')) continue
    if (field(row, [key]) !== parent) return false
  }
  return true
}

// The ordinary browser can display a sparse row. A rapid-transfer receipt
// additionally needs every supplied identity field to agree with that row.
export function duckFileMatches(row: Json, parent: string, id: string, bytes: number, digest: string): boolean {
  const algorithm = field(row, ['contentHashAlgorithm', 'content_hash_name']).toLowerCase().replace(/-/g, '')
  if (!digest || (id && (!duckRestoreId(id) || id === 'root'))) return false
  for (const key of ['contentHashAlgorithm', 'content_hash_name']) {
    if (row[key] !== undefined && field(row, [key]).toLowerCase().replace(/-/g, '') !== algorithm) return false
  }
  const keys = algorithm === 'md5' ? ['md5', 'MD5', 'contentHash', 'content_hash'] : ['md5', 'MD5']
  for (const key of keys) {
    if (row[key] !== undefined && contentMd5(field(row, [key])) !== digest) return false
  }
  if (!duckParentMatches(row, parent)) return false
  for (const key of ['fileId', 'file_id', 'id', 'resId', 'resourceId']) {
    if (row[key] !== undefined && (!id || field(row, [key]) !== id)) return false
  }
  for (const key of ['fileSize', 'size', 'file_size']) {
    if (row[key] !== undefined && field(row, [key]) !== String(bytes)) return false
  }
  if (['resType', 'res_type'].some((key: string) => row[key] !== undefined && field(row, [key]) !== '1') ||
    ['isDir', 'isdir', 'dir', 'isFolder', 'folder'].some((key: string) =>
      row[key] !== undefined && !['0', 'false'].includes(String(row[key])))) return false
  return true
}

export class Guangya extends Adapter {
  private async request(route: string, body: Json, assets: boolean = false, restoring: boolean = false): Promise<Json> {
    const response = await this.http.send({ method: 'POST', path: (assets ? '/assets/v1/' : '/userres/v1/') + route,
      headers: { 'Authorization': 'Bearer ' + this.login.access, 'did': this.login.device, 'dt': '4' },
      body: JSON.stringify(body) })
    checkDuckLogin(response)
    if (response['error'] || response['success'] === false || Number(response['code'] ?? 0) !== 0) {
      throw new Error('光鸭云盘拒绝请求，请检查授权和文件状态')
    }
    const data = response['data'] ? record(response['data']) : response
    if (route === 'file/get_file_list' && body['page'] === 0 && field(response, ['code']) === '0' &&
      data !== response && !Object.keys(data).length) return { 'list': new Array<Json>() }
    if (route === 'file/get_file_list' && !publicAllowed(response)) data['CanDownload'] = false
    if (route === 'get_res_download_url' && (!publicAllowed(response) || !publicAllowed(data) ||
      data['success'] === false || data['error'])) throw new Error('光鸭云盘不允许下载此文件')
    if (restoring) {
      duckResult(response)
      if (data !== response) duckResult(data)
      if (data['detail']) duckResult(record(data['detail']))
    }
    return data
  }

  async identify(): Promise<string> {
    const reply = await this.http.send({ method: 'GET', path: '/v1/user/me', headers: {
      'Authorization': 'Bearer ' + this.login.access, 'X-Client-Id': this.login.client, 'X-Client-Version': '0.0.1',
      'X-Device-Id': encodeURIComponent(this.login.device), 'X-Device-Model': 'chrome%2F131.0.0.0',
      'X-Device-Name': 'PC-Chrome', 'X-Os-Version': 'Win32', 'X-Platform-Version': '1'
    } })
    checkDuckLogin(reply)
    if (reply['error'] || reply['success'] === false || Number(reply['code'] ?? 0) !== 0) return ''
    return field(reply['data'] ? record(reply['data']) : reply, ['sub', 'user_id', 'userId'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = await this.request('get_assets', {}, true)
    return capacityOf(field(data, ['usedSpaceSize']), field(data, ['totalSpaceSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const result = new Listing()
    let restricted = false
    for (let page = 0; page < 200; page++) {
      const data = await this.request('file/get_file_list', { 'parentId': parent === '0' ? '' : parent,
        'pageSize': 100, 'orderBy': 0, 'sortType': 0, 'page': page })
      if (!publicAllowed(data)) restricted = true
      const rows = dataRows(data['list'] ?? data['items'] ?? data['files'] ?? data['records'] ?? data['content'])
      for (const row of rows) {
        if (!duckParentMatches(row, parent)) throw new Error('文件所在目录已变化，请刷新')
        const type = field(row, ['resType', 'res_type'])
        const folder = type === '2' || (type !== '1' && (!!row['dirName'] ||
          ['dir', 'directory', 'folder', '0'].includes(field(row, ['type', 'fileType']).toLowerCase()) ||
          ['isDir', 'isdir', 'dir', 'isFolder', 'folder'].some((key: string) => row[key] === true || Number(row[key]) === 1)))
        result.add(field(row, ['fileId', 'file_id', 'id', 'resId', 'resourceId']),
          field(row, ['fileName', 'name', 'filename', 'dirName', 'title']), folder,
          field(row, ['fileSize', 'size', 'file_size']), field(row, ['updatedAt', 'updateAt', 'updated_at', 'updateTime', 'mtime']), thumbnail(this.login.platform, row))
        const file = result.files[result.files.length - 1]
        if (!publicAllowed(row)) file.downloadBlocked = true
        if (!folder && file.bytes > 0 && (!type || type === '1')) {
          const algorithm = field(row, ['contentHashAlgorithm', 'content_hash_name']).toLowerCase().replace(/-/g, '')
          const md5 = contentMd5(field(row, algorithm === 'md5' ? ['contentHash', 'content_hash'] : ['md5']))
          if (duckFileMatches(row, parent, file.id, file.bytes, md5)) file.md5 = md5
        }
      }
      const total = Number(data['total'] ?? data['totalCount'] ?? 0)
      if (total > 0 ? result.files.length >= total : rows.length < 100) {
        if (restricted) result.files.forEach((file: DriveFile) => { file.downloadBlocked = true })
        return result.files
      }
      if (rows.length === 0) break
    }
    throw new Error('光鸭云盘未返回完整目录')
  }

  private async wait(data: Json, restoring: boolean = false): Promise<void> {
    const task = field(data, ['taskId'])
    if (!task) {
      if (restoring && (data['taskId'] !== undefined || (data['status'] !== undefined &&
        (field(data, ['status']) !== '2' || field(record(data['detail']), ['code']) !== '0')))) {
        throw new Error('光鸭未确认转存结果，请刷新目标目录核对')
      }
      return
    }
    if (restoring && !duckRestoreId(task)) throw new Error('光鸭转存任务标识无效，请刷新目标目录核对')
    for (let attempt = 0; attempt < 80; attempt++) {
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
      const state = await this.request('get_task_status', { 'taskId': task }, false, restoring)
      if (state['taskId'] !== undefined && field(state, ['taskId']) !== task) throw new Error('光鸭任务不匹配')
      const status = field(state, ['status'])
      if (status === '2') {
        const detail = record(state['detail'])
        if (field(detail, ['code']) === '0' && !detail['error'] && detail['success'] !== false) return
      }
      if (status !== '0' && status !== '1') throw new Error('光鸭云盘操作未成功，请刷新核对')
    }
    throw new Error('网盘仍在处理，请稍后刷新，勿重复提交')
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const ids = request.items.map((file: DriveFile) => file.id)
    if (this.login.platform !== 'guangya' || request.platform !== 'guangya' || !this.login.access || this.login.cookie ||
      !duckRestoreId(request.shareId) || !request.token || request.token === this.login.access || request.token.length > 8192 ||
      /[\x00-\x20\x7f]/.test(request.token) || (destination !== '0' && !duckRestoreId(destination)) ||
      request.items.some((file: DriveFile) => !!file.restoreBlocked || !!file.space || !!file.readOnly ||
        !!file.spaceId && file.spaceId !== '0') ||
      !ids.length || new Set<string>(ids).size !== ids.length || ids.some((id: string) => !duckRestoreId(id))) {
      throw new Error('分享目录或登录状态已变化，请重新打开分享')
    }
    const result = await this.request('restore_share', { 'accessToken': request.token, 'fileIds': ids,
      'parentId': destination === '0' ? '' : destination }, false, true)
    await this.wait(result, true)
    // This route can acknowledge a synchronous save without issuing IDs.
    // The caller still verifies the selected items in the destination.
    return []
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    const ids = this.shareSelection(items, pass, days, options)
    const type = options?.access === 'public' ? 0 : 1
    const data = await this.request('share_file', { 'fileIds': ids, 'title': shareName(items, options?.title),
      'validateDuration': days, 'shareType': type, 'code': pass, 'autoFillCode': false, 'trafficLimit': '0',
      'maxRestoreCount': 0, 'downloadType': 1 })
    return shareReceipt('guangya', pass, days, {
      id: field(data, ['shareId', 'id']), url: field(data, ['shareUrl']), password: data['code'],
      period: data['validateDuration'], invalid: (data['shareType'] !== undefined && field(data, ['shareType']) !== String(type)) ||
        wrongShareItems(ids, data['fileIds'])
    }, options)
  }

  async writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void> {
    if (target) await this.wait(await this.request('file/rename', { 'fileId': target.id, 'newName': name }))
    else {
      const result = await this.request('file/create_dir', { 'parentId': parent === '0' ? '' : parent,
        'dirName': name, 'failIfNameExist': true })
      if (!field(result, ['fileId', 'id']) || Number(result['resType']) === 1) throw new Error('网盘未确认新目录')
      created?.(field(result, ['fileId', 'id']))
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const body: Json = { 'fileIds': items.map((item: DriveFile) => item.id) }
    if (destination) body['parentId'] = destination === '0' ? '' : destination
    await this.wait(await this.request(destination ? 'file/move_file' : 'file/delete_file', body))
  }

  async direct(item: DriveFile): Promise<string> {
    if (!item.id || item.folder || item.space || item.downloadBlocked) throw new Error('请选择可下载的文件')
    const data = await this.request('get_res_download_url', { 'fileId': item.id })
    if (['fileId', 'file_id'].some((key: string) => data[key] !== undefined && field(data, [key]) !== item.id) ||
      (item.bytes > 0 && ['fileSize', 'size'].some((key: string) =>
        data[key] !== undefined && field(data, [key]) !== String(item.bytes)))) {
      throw new Error('光鸭云盘文件已变化，请刷新后再下载')
    }
    return checkLink(field(data, ['signedURL', 'signedUrl', 'downloadUrl', 'download_url', 'url', 'cdnUrl']))
  }

  downloadHeaders(_url: string): Fields {
    return { 'Referer': 'https://www.guangyapan.com/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' }
  }
}
