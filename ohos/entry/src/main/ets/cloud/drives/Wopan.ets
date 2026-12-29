import { DriveFile, fileType } from '../Files'
import { FamilySpaces } from './FamilySpaces'
import { woHeader, woEnvelope } from '../ShareCodec'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

const CLIENT = '1001000035'
// Web protocol parameter from WopanProtocol.webClientSecret. Only the
// api-user envelope uses it; wohome keeps its existing per-session key.
const USER_CHANNEL = 'iELf0UL07o6I8eRK'

export class Wopan extends Adapter {
  private downloadIds: Map<string, string> = new Map()
  private family: string = ''
  private areas?: FamilySpaces

  private spaces(): FamilySpaces {
    if (!this.areas) this.areas = new FamilySpaces('wopan')
    return this.areas
  }

  private async dispatch(key: string, params: Json): Promise<Json> {
    const access = this.login.access
    const classify = key === 'ClassifyRule'
    const profile = key === 'AppQueryUser'
    const channel = profile ? 'api-user' : 'wohome'
    const codec = profile ? USER_CHANNEL : access
    if (profile) params['accessToken'] = access
    else if (!classify) params['clientId'] = CLIENT
    const content: Json = { 'param': await woEnvelope(JSON.stringify(params), codec, true) }
    if (profile) content['clientId'] = CLIENT
    content[classify ? 'key' : 'secret'] = true
    const request: Json = { 'header': await woHeader(key, channel), 'body': content }
    const headers: Fields = { 'Accesstoken': access, 'X-YP-Access-Token': access,
      'X-PATH': '/h5/wocloud_ai/login', 'X-CM-SERVICE': 'PHONE', 'Client-Id': CLIENT,
      'X-YP-Client-Id': CLIENT, 'clientId': CLIENT, 'source-type': 'woapi', 'X-YP-Open-Version': 'v1.0',
      'requestTime': String(Date.now()), 'Referer': 'https://panservice.mail.wo.cn/h5/wocloud_ai/login' }
    const result = await this.http.send({ method: 'POST', path: '/' + channel + '/dispatcher',
      headers, body: JSON.stringify(request) })
    const resp = record(result['RSP'])
    if (String(result['STATUS']) !== '200' || resp['RSP_CODE'] !== '0000') {
      throw new Error('联通云盘未完成操作，请检查账号权限和文件状态')
    }
    const value = resp['DATA']
    if (!value) return {}
    if (typeof value === 'string') return record(JSON.parse(await woEnvelope(value, codec, false)) as Object)
    return record(value)
  }

  async identify(): Promise<string> {
    const user = await this.dispatch('AppQueryUser', {})
    return field(user, ['userId'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const user = this.login.quotaUser || this.login.subject
    if (!user || user.length > 128 || /[\x00-\x20]/.test(user)) return undefined
    const result = await this.dispatch('QueryCloudUsageInfo', { 'phoneNum': user })
    const data = record(result['usageInfo'])
    return capacityOf(field(data, ['byteUsedSize']), field(data, ['byteTotalSize']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const spaces = this.spaces()
    if (parent === '@spaces') {
      const version = spaces.begin()
      const data = await this.dispatch('FamilyUserCurrentEncode', {})
      const home = field(data, ['defaultHomeId'])
      if (!home) throw new Error('联通云盘未返回家庭空间信息')
      const roots = spaces.publish(version, home === '0' ? [] :
        [{ id: home, name: field(data, ['defaultHomeName', 'groupName']) || '家庭云' }])
      this.family = home
      return roots
    }
    const scope = spaces.locate(parent, true)
    const listing = new Listing()
    const downloads = new Map<string, string>()
    for (let page = 0; page < 200; page++) {
      const args: Json = { 'spaceType': scope ? '1' : '0', 'parentDirectoryId': scope ? scope.id || '0' : parent,
        'pageNum': page, 'pageSize': 100, 'sortRule': 1 }
      if (scope) args['familyId'] = scope.family
      const data = await this.dispatch('QueryAllFiles', args)
      if (scope && data['familyId'] && field(data, ['familyId']) !== scope.family) throw new Error('联通家庭空间已变化')
      const rows = dataRows(data['files'])
      for (const entry of rows) {
        const id = field(entry, ['id', 'fileId'])
        const type = field(entry, ['type'])
        if (type !== '0' && type !== '1') throw new Error('联通网盘项目类型无效')
        if (scope && entry['familyId'] && field(entry, ['familyId']) !== scope.family) throw new Error('联通家庭空间已变化')
        listing.add(id, field(entry, ['name', 'fileName']), type === '0', field(entry, ['size', 'fileSize']),
          field(entry, ['createTime']), thumbnail(this.login.platform, entry))
        if (type === '1') downloads.set(id, field(entry, ['fid']))
      }
      if (rows.length < 100) {
        const files = spaces.children(listing.files, scope)
        for (const file of files) {
          if (file.folder) continue
          const raw = spaces.locate(file.id, false, file)?.id ?? file.id
          this.downloadIds.set(file.id, downloads.get(raw) ?? '')
        }
        return files
      }
    }
    throw new Error('目录过大，请分目录打开')
  }

  async uploadZone(parent: string): Promise<string> {
    this.spaces().writable([], parent)
    const zone = await this.dispatch('GetZoneInfo', { 'appId': '10000001' })
    if (zone['url'] !== undefined && typeof zone['url'] !== 'string') throw new Error('host')
    return field(zone, ['url'])
  }

  async uploadType(name: string): Promise<string> {
    const types = record((await this.dispatch('ClassifyRule', {}))['fileTypes'])
    const extension = fileType(name)
    const type = Object.keys(types).includes(extension) ? field(record(types[extension]), ['type']) : ''
    return /^\d{1,4}$/.test(type) ? type : '5'
  }

  async uploadFolder(parent: string, name: string): Promise<string> {
    this.spaces().writable([], parent)
    if (!this.family) this.family = field(await this.dispatch('FamilyUserCurrentEncode', {}), ['defaultHomeId'])
    if (!this.family) throw new Error('联通云盘未返回空间编号')
    const data = await this.dispatch('CreateDirectory', { 'spaceType': '0', 'familyId': this.family,
      'parentDirectoryId': parent, 'directoryName': name })
    if (!field(data, ['id']) || (data['directoryName'] && data['directoryName'] !== name) ||
      (data['parentDirectoryId'] && field(data, ['parentDirectoryId']) !== parent)) {
      throw new Error('未确认新建目录，请刷新核对')
    }
    return field(data, ['id'])
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      await this.uploadFolder(parent, name)
      return
    }
    this.spaces().writable([target], parent)
    const type = target.folder ? '0' : await this.uploadType(name)
    await this.dispatch('RenameFileOrDirectory', { 'spaceType': '0', 'type': target.folder ? 0 : 1,
      'fileType': type, 'id': target.id, 'name': name })
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    this.spaces().writable(items, destination)
    const dirs = items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => f.id)
    const files = items.filter((f: DriveFile) => !f.folder).map((f: DriveFile) => f.id)
    if (destination) await this.dispatch('MoveFile', { 'dirList': dirs, 'fileList': files, 'targetDirId': destination,
      'sourceType': '0', 'targetType': '0', 'secret': false })
    else await this.dispatch('DeleteFile', { 'dirList': dirs, 'fileList': files, 'spaceType': '0', 'vipLevel': '0' })
  }

  async direct(item: DriveFile): Promise<string> {
    this.spaces().locate(item.id, false, item)
    const fid = this.downloadIds.get(item.id)
    if (!fid) throw new Error('下载标识缺失，请刷新目录')
    return this.downloadByFid(fid)
  }

  async shareFiles(shareId: string, folder: string): Promise<Json[]> {
    if (!/^[a-zA-Z0-9_-]{1,128}$/.test(shareId) || !/^[a-zA-Z0-9_-]{1,256}$/.test(folder)) {
      throw new Error('联通分享目录标识无效')
    }
    const data = await this.dispatch('QueryShareFiles', { 'directoryId': folder, 'id': shareId })
    return dataRows(data['files'])
  }

  async downloadByFid(fid: string): Promise<string> {
    if (!fid || fid.length > 512 || /[\x00-\x1f\x7f]/.test(fid)) throw new Error('联通文件标识无效')
    const data = await this.dispatch('GetDownloadUrlV2', { 'type': '1', 'fidList': [fid] })
    const matched = dataRows(data['list']).find((row: Json) => field(row, ['fid']) === fid)
    if (!matched) throw new Error('联通云盘未返回对应文件的下载地址')
    return checkLink(field(matched, ['downloadUrl']))
  }

  downloadHeaders(_url: string): Fields { return { 'Referer': 'https://pan.wo.cn/' } }
}
