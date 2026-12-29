import { util } from '@kit.ArkTS'
import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit'
import { DriveFile } from '../Files'
import { cookieValue } from './Session'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

function bytes(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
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

export class Mobile extends Adapter {
  private async api(action: string, params: Json, quota: boolean = false): Promise<Json> {
    const body = JSON.stringify(params)
    const headers: Fields = { 'Authorization': auth(this.login.access), 'mcloud-sign': await signature(body),
      'x-yun-channel-source': '10000034', 'x-yun-app-channel': '10000034', 'x-huawei-channelSrc': '10000034',
      'mcloud-version': '7.17.9', 'mcloud-client': '10701', 'mcloud-channel': '1000101', 'mcloud-route': '001',
      'x-yun-module-type': '100', 'x-yun-api-version': 'v1', 'x-yun-svc-type': '1', 'x-SvcType': '1',
      'caller': 'web', 'x-inner-ntwk': '2', 'CMS-DEVICE': 'default', 'x-m4c-src': '10002', 'x-m4c-caller': 'PC',
      'INNER-HCY-ROUTER-HTTPS': '1' }
    if (quota) {
      headers['Cookie'] = this.login.access
      const key = cookieValue(this.login.access, 'skey')
      if (key) headers['mcloud-skey'] = key
    }
    const reply = await this.http.send({ method: 'POST', path: (quota ? '/user/disk/' : '/hcy/') + action, body, headers })
    const code = field(reply, ['resultCode', 'code'])
    if (reply['success'] === false || !['', '0', '0000', '200'].includes(code)) throw new Error('移动云盘拒绝操作')
    return record(reply['data'])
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

  async list(parent: string): Promise<DriveFile[]> {
    const listing = new Listing()
    let cursor = ''
    do {
      const info: Json = { 'pageSize': 100 }
      if (cursor) info['pageCursor'] = cursor
      const data = await this.api('file/list', { 'pageInfo': info, 'orderBy': 'updated_at', 'orderDirection': 'DESC',
        'parentFileId': parent === '0' ? 'root' : parent, 'imageThumbnailStyleList': ['Small', 'Large'] })
      for (const row of dataRows(data['items'])) {
        listing.add(field(row, ['fileId']), field(row, ['name']), row['type'] === 'folder' ||
          row['isFolder'] === true || Number(row['isFolder']) === 1, field(row, ['size']), field(row, ['updatedAt']), thumbnail(this.login.platform, row))
      }
      cursor = field(data, ['nextPageCursor'])
      if (cursor.toLowerCase() === 'null') cursor = ''
      if (cursor) listing.next(cursor)
    } while (cursor)
    return listing.files
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (target) await this.api('file/update', { 'fileId': target.id, 'name': name })
    else {
      const dest = parent === '0' ? 'root' : parent
      const result = await this.api('file/create', { 'parentFileId': dest, 'name': name, 'description': '',
        'type': 'folder', 'fileRenameMode': 'force_rename' })
      if (!field(result, ['fileId']) || result['fileId'] === dest) throw new Error('未确认新建文件夹')
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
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
    return checkLink(field(await this.api('file/getDownloadUrl', { 'fileId': item.id }), ['downloadUrl', 'url']))
  }
}
