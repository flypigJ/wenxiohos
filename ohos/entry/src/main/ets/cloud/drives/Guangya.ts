import { DriveFile } from '../Files'
import { shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { Adapter, Capacity, capacityOf, thumbnail, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

export class Guangya extends Adapter {
  private async request(route: string, body: Json, assets: boolean = false): Promise<Json> {
    const response = await this.http.send({ method: 'POST', path: (assets ? '/assets/v1/' : '/userres/v1/') + route,
      headers: { 'Authorization': 'Bearer ' + this.login.access, 'did': this.login.device, 'dt': '4' },
      body: JSON.stringify(body) })
    if (response['error'] || response['success'] === false || Number(response['code'] ?? 0) !== 0) {
      throw new Error('光鸭云盘拒绝请求，请检查授权和文件状态')
    }
    return response['data'] ? record(response['data']) : response
  }

  async identify(): Promise<string> {
    const reply = await this.http.send({ method: 'GET', path: '/v1/user/me', headers: {
      'Authorization': 'Bearer ' + this.login.access, 'X-Client-Id': this.login.client, 'X-Client-Version': '0.0.1',
      'X-Device-Id': encodeURIComponent(this.login.device), 'X-Device-Model': 'chrome%2F131.0.0.0',
      'X-Device-Name': 'PC-Chrome', 'X-Os-Version': 'Win32', 'X-Platform-Version': '1'
    } })
    if (reply['error'] || reply['success'] === false || Number(reply['code'] ?? 0) !== 0) return ''
    return field(reply['data'] ? record(reply['data']) : reply, ['sub', 'user_id', 'userId'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = await this.request('get_assets', {}, true)
    return capacityOf(field(data, ['usedSpaceSize']), field(data, ['totalSpaceSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const result = new Listing()
    for (let page = 0; page < 200; page++) {
      const data = await this.request('file/get_file_list', { 'parentId': parent === '0' ? '' : parent,
        'pageSize': 100, 'orderBy': 0, 'sortType': 0, 'page': page })
      const rows = dataRows(data['list'] ?? data['items'] ?? data['files'] ?? data['records'] ?? data['content'])
      for (const row of rows) {
        const type = field(row, ['resType', 'res_type'])
        const folder = type === '2' || (type !== '1' && (!!row['dirName'] ||
          ['dir', 'directory', 'folder', '0'].includes(field(row, ['type', 'fileType']).toLowerCase()) ||
          ['isDir', 'isdir', 'dir', 'isFolder', 'folder'].some((key: string) => row[key] === true || Number(row[key]) === 1)))
        result.add(field(row, ['fileId', 'file_id', 'id', 'resId', 'resourceId']),
          field(row, ['fileName', 'name', 'filename', 'dirName', 'title']), folder,
          field(row, ['fileSize', 'size', 'file_size']), field(row, ['updatedAt', 'updateAt', 'updated_at', 'updateTime', 'mtime']), thumbnail(this.login.platform, row))
      }
      const total = Number(data['total'] ?? data['totalCount'] ?? 0)
      if (total > 0 ? result.files.length >= total : rows.length < 100) return result.files
      if (rows.length === 0) break
    }
    throw new Error('光鸭云盘未返回完整目录')
  }

  private async wait(data: Json): Promise<void> {
    const task = field(data, ['taskId'])
    if (!task) return
    for (let attempt = 0; attempt < 30; attempt++) {
      await new Promise<void>((resolve) => setTimeout(resolve, 800))
      const state = await this.request('get_task_status', { 'taskId': task })
      const status = Number(state['status'])
      if (status === 2 && Number(record(state['detail'])['code'] ?? 0) === 0) return
      if (status !== 0 && status !== 1) throw new Error('光鸭云盘操作未成功，请刷新核对')
    }
    throw new Error('网盘仍在处理，请稍后刷新，勿重复提交')
  }

  async share(items: DriveFile[], pass: string, days: number): Promise<string> {
    const ids = this.shareSelection(items, pass, days)
    const data = await this.request('share_file', { 'fileIds': ids, 'title': items[0].name,
      'validateDuration': days, 'shareType': 1, 'code': pass, 'autoFillCode': false, 'trafficLimit': '0',
      'maxRestoreCount': 0, 'downloadType': 1 })
    return shareReceipt('guangya', pass, days, {
      id: field(data, ['shareId', 'id']), url: field(data, ['shareUrl']), password: data['code'],
      period: data['validateDuration'], invalid: (data['shareType'] !== undefined && field(data, ['shareType']) !== '1') ||
        wrongShareItems(ids, data['fileIds'])
    })
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (target) await this.wait(await this.request('file/rename', { 'fileId': target.id, 'newName': name }))
    else {
      const result = await this.request('file/create_dir', { 'parentId': parent === '0' ? '' : parent,
        'dirName': name, 'failIfNameExist': true })
      if (!field(result, ['fileId', 'id']) || Number(result['resType']) === 1) throw new Error('网盘未确认新目录')
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const body: Json = { 'fileIds': items.map((item: DriveFile) => item.id) }
    if (destination) body['parentId'] = destination === '0' ? '' : destination
    await this.wait(await this.request(destination ? 'file/move_file' : 'file/delete_file', body))
  }

  async direct(item: DriveFile): Promise<string> {
    const data = await this.request('get_res_download_url', { 'fileId': item.id })
    return checkLink(field(data, ['signedURL', 'signedUrl', 'downloadUrl', 'download_url', 'url', 'cdnUrl']))
  }
}
