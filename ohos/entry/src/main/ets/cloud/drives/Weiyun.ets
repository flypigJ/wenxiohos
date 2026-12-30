import { DriveFile, exactLength } from '../Files'
import { publicAllowed } from '../ContentLinks'
import { cookieValue } from './Session'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, query, record } from './Protocol'

function unpack(value: Object | undefined): Json {
  return record(typeof value === 'string' ? JSON.parse(value) as Object : value)
}

function identity(cookie: string): Json {
  const qq = cookieValue(cookie, 'weiyun_qq_openid')
  const wx = cookieValue(cookie, 'weiyun_wx_openid')
  if (qq || wx) {
    const result: Json = { 'token_type': 3, 'login_key_type': 1540 }
    if (qq) result['qq_openid'] = qq
    if (wx) result['openid'] = wx
    return result
  }
  const open = cookieValue(cookie, 'openid')
  const token = cookieValue(cookie, 'access_token')
  if (open && token) return { 'token_type': 1, 'openid': open, 'open_appid': cookieValue(cookie, 'wy_appid'),
    'access_token': token, 'login_key_type': 192, 'login_key_value': token }
  return { 'token_type': 0, 'login_key_type': 27, 'login_key_value': cookieValue(cookie, 'p_skey'), 'openid': '' }
}

interface WeiyunPlacement {
  generation: number
  parent: string
  name: string
  bytes: number
  modified?: number
  exact?: boolean
  blocked?: boolean
}

export class Weiyun extends Adapter {
  private root: string = ''
  private user: string = ''
  private placements: Map<string, WeiyunPlacement> = new Map()
  private generation: number = 0
  private reading: Map<string, number> = new Map()
  private retired: boolean = false
  private currentUrl: string = ''
  private downloadCookie: string = ''

  private async call(name: string, cmd: number, args: Json, protocol: string = 'weiyunQdiskClient',
    beforeSend?: () => void): Promise<Json> {
    const info = identity(this.login.access)
    const params: Fields = { 'g_tk': cookieValue(this.login.access, 'wyctoken'), 'cmd': String(cmd) }
    const header: Json = { 'seq': Math.floor(Date.now() / 1000), 'cmd': cmd, 'wx_openid': info['openid'] ?? '',
      'user_flag': info['token_type'], 'type': 1, 'appid': 30013, 'version': 3, 'major_version': 3,
      'minor_version': 3, 'fix_version': 3 }
    if (info['qq_openid']) header['qq_openid'] = info['qq_openid']
    const lang: Json = { 'language_type': 2052 }
    const ext: Json = { 'token_info': info, 'language_info': lang }
    const req: Json = { 'ext_req_head': ext }
    req['.weiyun.' + name + 'MsgReq_body'] = args
    const body: Json = { 'ReqMsg_body': req }
    const envelope: Json = { 'req_header': JSON.stringify(header), 'req_body': JSON.stringify(body) }
    const reply = await this.http.send({ method: 'POST', path: '/webapp/json/' + protocol + '/' + name + '?' + query(params),
      headers: { 'Referer': 'https://www.weiyun.com/disk' }, body: JSON.stringify(envelope), beforeSend })
    const data = unpack(reply['data'] ?? reply['result'])
    const response = unpack(data['rsp_header'])
    if (reply['success'] === false || response['success'] === false ||
      (reply['ret'] !== undefined && reply['ret'] !== 0 && reply['ret'] !== '0') ||
      (response['retcode'] !== undefined && response['retcode'] !== 0 && response['retcode'] !== '0')) {
      throw new Error('微云拒绝操作，请检查文件权限和登录状态')
    }
    const result = unpack(unpack(data['rsp_body'])['RspMsg_body'])
    const label = 'weiyun.' + name + 'MsgRsp_body'
    const row = unpack(result['.' + label] ?? result[label] ?? result)
    if (row['success'] === false || (row['retcode'] !== undefined && field(row, ['retcode']) !== '0')) {
      throw new Error('微云未确认操作，请刷新后重试')
    }
    return row
  }

  private folder(id: string): string {
    if (id === '0' && !this.root) throw new Error('请先打开微云根目录')
    return id === '0' ? this.root : id
  }

  private key(item: DriveFile): string {
    return (item.folder ? 'd:' : 'f:') + item.id
  }

  // Never infer a selected file's parent from the last directory to finish.
  // ArkUI may clone a row, so compare its original placement and metadata.
  private owner(item: DriveFile): string {
    const row = this.placements.get(this.key(item))
    if (!row || !item.listedParent || row.parent !== item.listedParent || item.id === this.root ||
      row.name !== item.name || row.modified !== item.modified || row.bytes !== item.bytes ||
      row.exact !== item.exactBytes || row.blocked !== item.downloadBlocked) {
      throw new Error('文件位置或内容已变更，请刷新微云目录')
    }
    return this.folder(row.parent)
  }

  private async writeRows(name: string, cmd: number, args: Json, items: DriveFile[], parent: string): Promise<void> {
    const check = (): void => {
      if (items.some((item: DriveFile) => this.owner(item) !== parent)) throw new Error('微云文件位置已变更')
    }
    check()
    const sources = items.map((item: DriveFile) => this.placements.get(this.key(item)))
    try {
      await this.call(name, cmd, args, 'weiyunQdiskClient', check)
    } finally {
      // A lost reply can follow a successful write. Require a fresh listing
      // without dropping a newer confirmation that arrived in the meantime.
      items.forEach((item: DriveFile, index: number) => {
        const key = this.key(item)
        const source = sources[index]
        if (source) this.reading.delete(source.parent)
        if (this.placements.get(key) === source) this.placements.delete(key)
      })
    }
  }

  async identify(): Promise<string> {
    return this.user
  }

  async capacity(): Promise<Capacity | undefined> {
    const user = await this.call('DiskUserInfoGet', 2201, { 'is_get_upload_flow_flag': false,
      'is_get_high_speed_flow_info': false, 'is_get_weiyun_flag': false, 'is_get_space_clean_info': false,
      'is_get_user_reward_info': false })
    const root = field(user, ['main_dir_key'])
    const uin = field(user, ['uin'])
    if (!/^[1-9]\d{0,31}$/.test(uin) || !root ||
      (typeof user['uin'] === 'number' && !Number.isSafeInteger(Number(uin)))) throw new Error('微云未确认当前用户')
    if ((this.root && this.root !== root) || (this.user && this.user !== uin)) throw new Error('账号已变更，请重新登录')
    this.root = root
    this.user = uin
    return capacityOf(field(user, ['used_space']), field(user, ['total_space']))
  }

  close(): void {
    this.retired = true
    this.reading.clear()
    this.placements.clear()
    super.close()
  }

  async list(parent: string): Promise<DriveFile[]> {
    if (this.retired) throw new Error('已停止')
    const generation = ++this.generation
    this.reading.set(parent, generation)
    try {
      return await this.readDirectory(parent, generation)
    } finally {
      if (this.reading.get(parent) === generation) this.reading.delete(parent)
    }
  }

  private async readDirectory(parent: string, generation: number): Promise<DriveFile[]> {
    if (!this.root) await this.capacity()
    const changed = '微云目录已变更，请刷新'
    if (this.reading.get(parent) !== generation) throw new Error(changed)
    const directory = this.folder(parent)
    const listing = new Listing()
    for (let page = 0; page < 100; page++) {
      const before = listing.files.length
      const data = await this.call('DiskDirList', 2208, { 'dir_key': directory, 'start': before,
        'count': 500, 'sort_field': 1, 'reverse_order': false, 'get_type': 0, 'get_abstract_url': false,
        'get_dir_detail_info': false }, 'weiyunQdisk')
      if (this.reading.get(parent) !== generation) throw new Error(changed)
      let visible = 0
      for (const kind of ['dir', 'file']) {
        const folder = kind === 'dir'
        for (const row of dataRows(data[kind + '_list'] ?? [])) {
          const id = field(row, [folder ? 'dir_key' : 'file_id'])
          const bytes = exactLength(row['file_size'])
          listing.add(id, field(row, [folder ? 'dir_name' : 'filename']), folder, String(bytes ?? 0),
            field(row, [kind + '_mtime']), thumbnail(this.login.platform, row), bytes !== undefined)
          if (!folder && (!publicAllowed(data) || !publicAllowed(row) ||
            (row['file_size'] !== undefined && bytes === undefined))) {
            listing.files[listing.files.length - 1].downloadBlocked = true
          }
        }
        const all = Number(data['total_' + kind + '_count'] ?? 0)
        const hidden = Number(data['hide_' + kind + '_count'] ?? 0)
        if (!(hidden >= 0 && hidden <= all)) throw new Error('微云目录计数无效')
        visible += all - hidden
      }
      if (data['finish_flag'] === true || Number(data['finish_flag']) === 1) {
        if (listing.files.length < visible) throw new Error('微云目录尚未完整返回')
        // A newer read can have confirmed a move to a different parent.
        if (listing.files.some((file: DriveFile) =>
          (this.placements.get(this.key(file))?.generation ?? 0) > generation)) throw new Error(changed)
        // Incomplete pages must never change the parent used for the next operation.
        this.placements.forEach((row: WeiyunPlacement, key: string) => {
          if (row.parent === parent) this.placements.delete(key)
        })
        for (const item of listing.files) {
          item.listedParent = parent
          this.placements.set(this.key(item), { generation, parent, name: item.name, bytes: item.bytes, modified: item.modified,
            exact: item.exactBytes, blocked: item.downloadBlocked })
        }
        return listing.files
      }
      if (listing.files.length === before) break
    }
    throw new Error('微云目录分页异常，请刷新')
  }

  private async ancestor(id: string, forbidden: string[] = []): Promise<string> {
    const result = await this.call('LibDirPathGet', 26150, { 'dir_key': id }, 'weiyunFileLibClient')
    const path = dataRows(result['items'])
    const dir = path.find((row: Json) => field(row, ['dir_key']) === id)
    if (!dir || path.some((row: Json) => forbidden.includes(field(row, ['dir_key'])))) throw new Error('目标目录无效')
    return field(dir, ['pdir_key'])
  }

  async uploadTarget(parent: string): Promise<Json> {
    if (!this.root) await this.capacity()
    const dir = this.folder(parent)
    const grand = await this.ancestor(dir)
    if (!/^[A-Za-z0-9_-]{1,256}$/.test(dir) || (grand && !/^[A-Za-z0-9_-]{1,256}$/.test(grand)) ||
      (!grand && dir !== this.root)) throw new Error('space')
    return { 'ppdir_key': grand, 'pdir_key': dir }
  }

  async uploadFolder(parent: string, name: string): Promise<string> {
    const data = await this.uploadTarget(parent)
    data['dir_name'] = name
    data['file_exist_option'] = 2
    data['create_type'] = 1
    const created = await this.call('DiskDirCreate', 2614, data)
    const id = field(created, ['dir_key'])
    if (!/^[a-zA-Z0-9_-]{1,256}$/.test(id) || id === '0' || id === this.root || id === data['pdir_key'] ||
      (created['dir_name'] !== undefined && created['dir_name'] !== name) ||
      (created['pdir_key'] !== undefined && created['pdir_key'] !== data['pdir_key'])) {
      throw new Error('新建文件夹未确认，请刷新列表')
    }
    return id
  }

  // DriveTransport authenticates only at www.weiyun.com. The file body is
  // sent separately, to a fixed upload endpoint without the login cookie.
  async preUpload(payload: Json): Promise<Json> {
    const csrf = cookieValue(this.login.access, 'wyctoken')
    if (!/^[a-zA-Z0-9_-]{1,128}$/.test(csrf)) throw new Error('login')
    return this.http.send({ method: 'POST', path: '/api/v3/ftn_pre_upload?g_tk=' + csrf + '&cmd=247120',
      headers: { 'Referer': 'https://www.weiyun.com/disk' }, body: JSON.stringify(payload) })
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    if (!target) {
      await this.uploadFolder(parent, name)
      return
    }
    const dir = this.folder(parent)
    if (this.owner(target) !== dir) throw new Error('微云文件位置已变更')
    const grand = await this.ancestor(dir)
    const data: Json = { 'ppdir_key': grand, 'pdir_key': dir }
    data[target.folder ? 'dir_key' : 'file_id'] = target.id
    data[target.folder ? 'src_dir_name' : 'src_filename'] = target.name
    data[target.folder ? 'dst_dir_name' : 'filename'] = name
    await this.writeRows(target.folder ? 'DiskDirAttrModify' : 'DiskFileRename', target.folder ? 2615 : 2605, data, [target], dir)
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const parent = this.owner(items[0])
    if (!items.every((f: DriveFile) => this.owner(f) === parent)) throw new Error('请选择同一目录中的文件')
    const ancestor = await this.ancestor(parent)
    if (items.some((f: DriveFile) => this.owner(f) !== parent)) throw new Error('微云文件位置已变更')
    const files: Json[] = []
    const dirs: Json[] = []
    for (const f of items) {
      const args: Json = { 'ppdir_key': ancestor, 'pdir_key': parent }
      args[f.folder ? 'dir_key' : 'file_id'] = f.id
      args[f.folder ? 'dir_name' : 'filename'] = f.name
      if (f.folder) dirs.push(args)
      else files.push(args)
    }
    const data: Json = {}
    if (dirs.length) data['dir_list'] = dirs
    if (files.length) data['file_list'] = files
    if (!destination) {
      await this.writeRows('DiskDirFileBatchDeleteEx', 2509, data, items, parent)
      return
    }
    const dest = this.folder(destination)
    data['src_ppdir_key'] = ancestor
    data['src_pdir_key'] = parent
    data['dst_ppdir_key'] = await this.ancestor(dest, items.filter((f: DriveFile) => f.folder).map((f: DriveFile) => f.id))
    data['dst_pdir_key'] = dest
    await this.writeRows('DiskDirFileBatchMove', 2618, data, items, parent)
  }

  async direct(item: DriveFile): Promise<string> {
    this.downloadCookie = ''
    this.currentUrl = ''
    if (item.folder || item.downloadBlocked) throw new Error('微云未授权此文件下载')
    const parent = this.owner(item)
    const args: Json = { 'pdir_key': parent, 'file_id': item.id }
    const result = await this.call('DiskFileBatchDownload', 2402, { 'file_list': [args], 'download_type': 0 },
      'weiyunQdiskClient', () => {
        if (this.owner(item) !== parent) throw new Error('微云文件位置已变更')
      })
    const rows = dataRows(result['file_list'])
    if (rows.length !== 1 || field(rows[0], ['retcode']) !== '0' || !publicAllowed(result) ||
      !publicAllowed(rows[0]) || rows[0]['success'] === false) throw new Error('微云未确认文件下载权限')
    const row = rows[0]
    const name = field(row, ['cookie_name'])
    const value = field(row, ['cookie_value'])
    const url = checkLink(field(row, ['download_url']))
    if (this.owner(item) !== parent || (row['file_id'] !== undefined && field(row, ['file_id']) !== item.id) ||
      (row['pdir_key'] !== undefined && field(row, ['pdir_key']) !== parent) ||
      (row['filename'] !== undefined && row['filename'] !== item.name) ||
      (row['file_size'] !== undefined && item.exactBytes !== false && exactLength(row['file_size']) !== item.bytes)) {
      throw new Error('微云下载文件不匹配，请刷新目录')
    }
    if (name || value) {
      if (!/^https:\/\/(?:[a-z0-9-]+\.)*(?:weiyun\.com|weiyun\.cn|qq\.com|qq\.net|gtimg\.com)(?::443)?\//i.test(url)) {
        throw new Error('微云下载授权不能发送到该地址')
      }
      if (!/^[a-zA-Z0-9_.-]{1,128}$/.test(name) || !value || value.length > 8192 || /[;\x00-\x1f\x7f]/.test(value) ||
        /^(?:p_skey|skey|uin|p_uin|wyctoken|access_token|openid|weiyun_qq_openid|weiyun_wx_openid)$/i.test(name)) {
        throw new Error('微云下载授权无效')
      }
      this.downloadCookie = name + '=' + value
    }
    this.currentUrl = url
    return url
  }

  downloadHeaders(url: string): Fields {
    if (url !== this.currentUrl) throw new Error('微云下载链接已更新')
    const headers: Fields = { 'Referer': 'https://www.weiyun.com/', 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; ' +
      'Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' }
    if (this.downloadCookie) headers['Cookie'] = this.downloadCookie
    this.currentUrl = ''
    this.downloadCookie = ''
    return headers
  }
}
