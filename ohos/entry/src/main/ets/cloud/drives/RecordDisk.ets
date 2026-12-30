// The two official browser clients use matching resource and paging formats,
// but distinct hosts, timestamp codecs and URL prefixes.
import { util } from '@kit.ArkTS'
import { independentContent, publicAllowed } from '../ContentLinks'
import { DriveFile } from '../Files'
import { ShareOptions, shareReceipt } from '../ShareCapabilities'
import { recordField } from '../ShareCodec'
import { Adapter, RestoreRequest, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, query, record } from './Protocol'

function numericPart(id: string): string {
  if (!/^(?:0|[df]:[1-9]\d*)$/.test(id)) throw new Error('目录标识已变更，请重新打开')
  return id === '0' ? id : id.slice(2)
}

export class RecordDisk extends Adapter {
  private fallback: string = util.generateRandomUUID(true)
  private user: string = ''

  private async call(path: string, extra: Fields, body?: Json, now: number = Date.now()): Promise<Json> {
    const plane = this.login.platform === 'feijipan'
    const download = path === '/file/redirect'
    const prefix = download ? (plane ? '/ws' : '/unproved') : (plane ? '/app' : '/proved')
    const uuid = this.login.device || this.fallback
    const common: Fields = { 'uuid': uuid, 'devType': '6', 'devCode': uuid, 'devModel': 'chrome',
      'devVersion': plane ? '132' : '125', 'appVersion': '', 'timestamp': await recordField(String(now), plane) }
    if (!download) common['extra'] = '2'
    const token = encodeURIComponent(this.login.access).replace(/%3A/gi, ':')
    const route = prefix + path + '?' + query(common) + '&appToken=' + token +
      (Object.keys(extra).length ? '&' + query(extra) : '')
    const data = await this.http.send({ method: body ? 'POST' : 'GET', path: route,
      headers: { 'Accept-Language': 'zh-CN' }, body: body ? JSON.stringify(body) : undefined, location: download })
    const code = data['code']
    if (code === -2 || code === '-2' || (!plane && (code === -1 || code === '-1'))) {
      throw new Error('登录已过期，请重新登录')
    }
    if (download && (code === undefined || code === 0 || code === '0')) return data
    if (Number(code) !== 200) throw new Error('网盘未接受操作，请核对登录状态和权限')
    return data
  }

  async identify(): Promise<string> {
    if (!this.user) await this.capacity()
    return this.user
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = record((await this.call('/user/account/map', {}))['map'])
    const user = field(data, ['userId'])
    if (!/^\d+$/.test(user) || this.user && this.user !== user) throw new Error('账号已变更，请重新登录')
    const extras = [field(data, ['vipSize']) || '0', field(data, ['rewardSize']) || '0']
    if (this.login.platform === 'feijipan') {
      const info = record((await this.call('/user/info/map', {}))['map'])
      if (user !== field(info, ['userId'])) throw new Error('账号已切换，请重新打开网盘')
      extras.push(field(data, ['contractSize']) || '0')
    }
    this.user = user
    return capacityOf(field(data, ['usedSize']), field(data, ['totalSize']), 1024, extras)
  }

  async list(parent: string): Promise<DriveFile[]> {
    const result = new Listing()
    for (let page = 1; page <= 334; page++) {
      const data = await this.call('/record/file/list', {
        'offset': String(page), 'limit': '60', 'folderId': numericPart(parent), 'type': '0'
      })
      const rows = dataRows(data['list'])
      for (const row of rows) {
        const folder = Number(row['fileType']) === 2
        const id = (folder ? 'd:' : 'f:') + field(row, [folder ? 'folderId' : 'fileId'])
        numericPart(id)
        result.add(id, field(row, [folder ? 'folderName' : 'fileName']), folder,
          String(Math.round(Number(row['fileSize']) * 1024)), field(row, ['updTime', 'addTime']), thumbnail(this.login.platform, row), false)
      }
      const count = Number(data['totalPage'])
      if (count > 0 ? page >= count : rows.length < 60) return result.files
      if (!rows.length) break
    }
    throw new Error('分页不完整，请重新打开目录')
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    this.shareSelection(items, pass, days, options)
    if (this.login.platform !== 'feijipan' ||
      items.some((item: DriveFile) => !item.id.startsWith(item.folder ? 'd:' : 'f:'))) {
      throw new Error('请选择小飞机网盘中的文件或目录')
    }
    const folders = items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => numericPart(f.id))
    const files = items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => numericPart(f.id))
    const data = await this.call('/share/url', {}, { 'folderIds': folders.join(','), 'fileIds': files.join(','),
      'code': pass, 'term': days, 'amt': '', 'freeDownload': 1, 'showRecommend': 0, 'showUpTime': 1,
      'showDownloads': 0, 'showComments': 0, 'showStars': 0, 'showLikes': 0 })
    return shareReceipt('feijipan', pass, days, { url: field(data, ['shareUrl']), password: data['shareCode'],
      period: data['term'], invalid: data['success'] === false }, options)
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      const data = await this.call('/file/folder/save', {}, {
        'folderDesc': '', 'folderId': numericPart(parent), 'folderName': name })
      const rows = dataRows(data['list'])
      if (rows.length !== 1 || !field(rows[0], ['id'])) throw new Error('网盘未确认新目录')
      return
    }
    const prefix = target.folder ? 'folder' : 'file'
    const body: Json = {}
    body[prefix + 'Id'] = numericPart(target.id)
    body[prefix + 'Name'] = name
    await this.call(target.folder ? '/file/folder/edit' : '/file/edit', {}, body)
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const items = request.items
    if (request.platform !== 'feijipan' || this.login.platform !== 'feijipan' ||
      !/^[a-zA-Z0-9]{4,64}$/.test(request.shareId) || !/^[A-Za-z0-9_-]{0,32}$/.test(request.code) ||
      !/^(0|d:[1-9]\d{0,31})$/.test(destination) || !items.length || items.length > 100 ||
      items.some((item: DriveFile) => !/^[1-9]\d{0,31}$/.test(item.id) || !item.name ||
        item.restoreBlocked || item.readOnly || item.space) ||
      new Set(items.map((item: DriveFile) => (item.folder ? 'd:' : 'f:') + item.id)).size !== items.length) {
      throw new Error('小飞机转存信息无效')
    }
    const result = await this.call('/file/transfer', {}, {
      'shareId': request.shareId, 'code': request.code, 'folderId': numericPart(destination),
      'targetFileId': items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => f.id).join(','),
      'targetFolderId': items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => f.id).join(',')
    })
    if (result['success'] === false || result['error'] || Number(result['failedCount'] ?? 0) !== 0) {
      throw new Error('小飞机未确认转存结果，请刷新网盘核对')
    }
    // This endpoint acknowledges the operation without returning file ids.
    // A fresh destination listing must verify every selected item.
    return []
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const body: Json = {
      'folderIds': items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => numericPart(f.id)).join(','),
      'fileIds': items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => numericPart(f.id)).join(',')
    }
    if (destination) body['targetId'] = numericPart(destination)
    else body['status'] = 0
    await this.call(destination ? '/file/folder/move' : '/file/delete', {}, body)
  }

  downloadHeaders(_url: string): Fields {
    const web = this.login.platform === 'feijipan' ? 'https://www.feijipan.com' : 'https://www.ilanzou.com'
    return { 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36',
      'Origin': web, 'Referer': web + '/', 'Accept-Language': 'zh-CN' }
  }

  async direct(item: DriveFile): Promise<string> {
    if (item.folder || item.downloadBlocked || !item.id.startsWith('f:')) throw new Error('请选择可下载的文件')
    const plane = this.login.platform === 'feijipan'
    if (!this.user) await this.capacity()
    const time = Date.now()
    const id = numericPart(item.id)
    const data = await this.call('/file/redirect', { 'enable': '1',
      'downloadId': await recordField(id + '|' + this.user, plane), 'auth': await recordField(id + '|' + time, plane)
    }, undefined, time)
    const nested = data['data'] && typeof data['data'] === 'object' ? record(data['data']) : undefined
    if (!publicAllowed(data) || (nested && !publicAllowed(nested))) throw new Error('网盘不允许下载此文件')
    const target = field(data, ['url']) || (nested ? field(nested, ['url']) : '')
    const api = plane ? 'https://api.feijipan.com' : 'https://apis.ilanzou.com'
    const address = target.startsWith('//') ? 'https:' + target : target.startsWith('/') ?
      api + target : /^(?:[a-z0-9_-]+\/)+[^\s]+$/i.test(target) ? api + '/' + target : target
    if (!independentContent(address, this.login.access)) throw new Error('网盘未提供独立下载地址')
    return checkLink(address)
  }
}
