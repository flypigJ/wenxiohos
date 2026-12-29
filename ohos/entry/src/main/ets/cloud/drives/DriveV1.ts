// The Xunlei and PikPak web clients share the drive/v1 file contract.
import { DriveFile } from '../Files'
import { shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, query, record } from './Protocol'

const FILES = '/drive/v1/files'

export class DriveV1 extends Adapter {
  private async call(method: string, path: string, body?: Json): Promise<Json> {
    const headers: Fields = {
      'Authorization': 'Bearer ' + this.login.access, 'X-Device-Id': this.login.device, 'X-Client-Id': this.login.client
    }
    if (this.login.platform === 'xunlei') headers['X-Client-Version'] = '1.93.9'
    else {
      headers['X-Sdk-Version'] = '8.1.4'
      headers['X-Protocol-Version'] = '301'
    }
    if (this.login.verification) headers['X-Captcha-Token'] = this.login.verification
    const result = await this.http.send({ method, path, headers, body: body ? JSON.stringify(body) : undefined })
    if (result['error'] || Number(result['error_code'] ?? 0) !== 0) {
      throw new Error('网盘拒绝请求，请在官网登录或完成验证')
    }
    return result
  }

  async identify(): Promise<string> {
    if (this.login.platform !== 'pikpak') return ''
    const info = await this.call('GET', '/v1/user/me')
    return field(info, ['sub'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = record((await this.call('GET', '/drive/v1/about'))['quota'])
    return capacityOf(field(data, ['usage']), field(data, ['limit']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const result = new Listing()
    const xunlei = this.login.platform === 'xunlei'
    let cursor = ''
    do {
      const params: Fields = { 'parent_id': parent === '0' ? '' : parent, 'page_token': cursor,
        'limit': xunlei ? '100' : '500', 'with_audit': String(xunlei), 'filters': '{"trashed":{"eq":false}}' }
      params['thumbnail_size'] = xunlei ? 'SIZE_LARGE' : 'SIZE_SMALL'
      const response = await this.call('GET', FILES + '?' + query(params))
      for (const row of dataRows(response['files'])) {
        const kind = field(row, ['kind'])
        if (kind !== 'drive#file' && kind !== 'drive#folder') throw new Error('无法确认项目类型')
        if (row['trashed'] === true) continue
        result.add(field(row, ['id']), field(row, ['name']), kind === 'drive#folder',
          field(row, ['size']), field(row, ['modified_time', 'updated_time', 'created_time']), thumbnail(this.login.platform, row))
      }
      cursor = field(response, ['next_page_token'])
      if (cursor) result.next(cursor)
    } while (cursor)
    return result.files
  }

  async share(items: DriveFile[], pass: string, days: number): Promise<string> {
    const ids = this.shareSelection(items, pass, days)
    const platform = this.login.platform
    let body: Json
    if (platform === 'xunlei') {
      const params: Json = { 'subscribe_push': 'false', 'WithPassCodeInLink': 'true',
        'with_pass_code_in_link': 'true', 'pass_code': pass }
      body = { 'file_ids': ids, 'share_to': 'copy', 'params': params, 'title': items[0].name,
        'restore_limit': '-1', 'expiration_days': String(days) }
    } else if (platform === 'pikpak') {
      body = { 'file_ids': ids, 'expiration_days': days, 'share_to': 'encryptedlink',
        'pass_code_option': 'REQUIRED', 'custom_pass_code': pass }
    } else throw new Error('此网盘不支持创建分享')
    const result = await this.call('POST', '/drive/v1/share', body)
    return shareReceipt(platform, pass, days, {
      url: field(result, ['share_url']), id: field(result, ['share_id']), password: result['pass_code'],
      period: result['expiration_days'], invalid: result['success'] === false || result['share_to'] === 'publiclink' ||
        result['pass_code_option'] === 'NOT_REQUIRED' || wrongShareItems(ids, result['file_ids'])
    })
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (target) {
      await this.call('PATCH', FILES + '/' + encodeURIComponent(target.id), { 'name': name })
      return
    }
    const body: Json = { 'kind': 'drive#folder', 'name': name, 'parent_id': parent === '0' ? '' : parent }
    if (this.login.platform === 'xunlei') body['space'] = ''
    const result = await this.call('POST', FILES, body)
    const folder = result['file'] ? record(result['file']) : result
    if (!field(folder, ['id']) || folder['kind'] && folder['kind'] !== 'drive#folder') {
      throw new Error('创建结果未确认，请刷新目录')
    }
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const xunlei = this.login.platform === 'xunlei'
    const body: Json = { 'ids': items.map((item: DriveFile) => item.id) }
    if (xunlei) body['space'] = ''
    if (destination) {
      const target: Json = { 'parent_id': destination === '0' ? '' : destination }
      if (xunlei) target['space'] = ''
      body['to'] = target
    }
    await this.call('POST', FILES + (destination ? ':batchMove' : ':batchTrash'), body)
  }

  async direct(item: DriveFile): Promise<string> {
    const params = this.login.platform === 'xunlei' ?
      '_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=hdr10&with=subtitle_files&with=task&with=public_share_tag' :
      'thumbnail_size=SIZE_SMALL'
    const data = await this.call('GET', FILES + '/' + encodeURIComponent(item.id) + '?' + params)
    if (data['id'] && data['id'] !== item.id || item.bytes > 0 && data['size'] && Number(data['size']) !== item.bytes) {
      throw new Error('文件已发生变化，请刷新后再下载')
    }
    const links = data['links'] ? record(data['links']) : undefined
    const download = links ? links['application/octet-stream'] : undefined
    return checkLink((download ? field(record(download), ['url']) : '') || field(data, ['web_content_link']))
  }
}
