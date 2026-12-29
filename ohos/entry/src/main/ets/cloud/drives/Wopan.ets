import { DriveFile, fileType } from '../Files'
import { woHeader, woEnvelope } from '../ShareCodec'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

const CLIENT = '1001000035'

export class Wopan extends Adapter {
  private downloadIds: Map<string, string> = new Map()
  private family: string = ''

  private async dispatch(key: string, params: Json): Promise<Json> {
    const access = this.login.access
    const classify = key === 'ClassifyRule'
    if (!classify) params['clientId'] = CLIENT
    const content: Json = { 'param': await woEnvelope(JSON.stringify(params), access, true) }
    content[classify ? 'key' : 'secret'] = true
    const request: Json = { 'header': await woHeader(key, 'wohome'), 'body': content }
    const headers: Fields = { 'Accesstoken': access, 'X-YP-Access-Token': access,
      'X-PATH': '/h5/wocloud_ai/login', 'X-CM-SERVICE': 'PHONE', 'Client-Id': CLIENT,
      'X-YP-Client-Id': CLIENT, 'clientId': CLIENT, 'source-type': 'woapi', 'X-YP-Open-Version': 'v1.0',
      'requestTime': String(Date.now()), 'Referer': 'https://panservice.mail.wo.cn/h5/wocloud_ai/login' }
    const result = await this.http.send({ method: 'POST', path: '/wohome/dispatcher',
      headers, body: JSON.stringify(request) })
    const resp = record(result['RSP'])
    if (String(result['STATUS']) !== '200' || resp['RSP_CODE'] !== '0000') {
      throw new Error('联通云盘未完成操作，请检查账号权限和文件状态')
    }
    const value = resp['DATA']
    if (!value) return {}
    if (typeof value === 'string') return record(JSON.parse(await woEnvelope(value, access, false)) as Object)
    return record(value)
  }

  async capacity(): Promise<Capacity | undefined> {
    const user = this.login.subject
    if (!user || user.length > 128 || /[\x00-\x20]/.test(user)) return undefined
    const result = await this.dispatch('QueryCloudUsageInfo', { 'phoneNum': user })
    const data = record(result['usageInfo'])
    return capacityOf(field(data, ['byteUsedSize']), field(data, ['byteTotalSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const listing = new Listing()
    for (let page = 0; page < 200; page++) {
      const data = await this.dispatch('QueryAllFiles', { 'spaceType': '0', 'parentDirectoryId': parent,
        'pageNum': page, 'pageSize': 100, 'sortRule': 1 })
      const rows = dataRows(data['files'])
      for (const entry of rows) {
        const id = field(entry, ['id', 'fileId'])
        const type = field(entry, ['type'])
        if (type !== '0' && type !== '1') throw new Error('联通网盘项目类型无效')
        listing.add(id, field(entry, ['name', 'fileName']), type === '0', field(entry, ['size', 'fileSize']),
          field(entry, ['createTime']), thumbnail(this.login.platform, entry))
        if (type === '1') this.downloadIds.set(id, field(entry, ['fid']))
      }
      if (rows.length < 100) return listing.files
    }
    throw new Error('目录过大，请分目录打开')
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      if (!this.family) this.family = field(await this.dispatch('FamilyUserCurrentEncode', {}), ['defaultHomeId'])
      if (!this.family) throw new Error('联通云盘未返回空间编号')
      const data = await this.dispatch('CreateDirectory', { 'spaceType': '0', 'familyId': this.family,
        'parentDirectoryId': parent, 'directoryName': name })
      if (!field(data, ['id'])) throw new Error('未确认新建目录，请刷新核对')
      return
    }
    let type = '0'
    if (!target.folder) {
      const rules = record((await this.dispatch('ClassifyRule', {}))['fileTypes'])
      const ext = fileType(name)
      const row = Object.keys(rules).includes(ext) ? rules[ext] : undefined
      type = row ? field(record(row), ['type']) || '5' : '5'
    }
    await this.dispatch('RenameFileOrDirectory', { 'spaceType': '0', 'type': target.folder ? 0 : 1,
      'fileType': type, 'id': target.id, 'name': name })
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const dirs = items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => f.id)
    const files = items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => f.id)
    if (destination) await this.dispatch('MoveFile', { 'dirList': dirs, 'fileList': files, 'targetDirId': destination,
      'sourceType': '0', 'targetType': '0', 'secret': false })
    else await this.dispatch('DeleteFile', { 'dirList': dirs, 'fileList': files, 'spaceType': '0', 'vipLevel': '0' })
  }

  async direct(item: DriveFile): Promise<string> {
    const fid = this.downloadIds.get(item.id)
    if (!fid) throw new Error('下载标识缺失，请刷新目录')
    const data = await this.dispatch('GetDownloadUrlV2', { 'type': '1', 'fidList': [fid] })
    const matched = dataRows(data['list']).find((row: Json) => field(row, ['fid']) === fid)
    if (!matched) throw new Error('联通云盘未返回对应文件的下载地址')
    return checkLink(field(matched, ['downloadUrl']))
  }

  downloadHeaders(_url: string): Fields { return { 'Referer': 'https://pan.wo.cn/' } }
}
