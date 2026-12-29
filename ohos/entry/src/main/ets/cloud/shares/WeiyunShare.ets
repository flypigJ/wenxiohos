// AGPL-3.0-only. The directory contract follows the web share RPC and
// drives/Weiyun.ets. A share never imports a user's disk login or calls a save API.
import { publicAllowed } from '../ContentLinks'

type WeiObject = Record<string, Object>
type WeiFields = Record<string, string>

export interface WeiyunShareRequest {
  url: string
  headers: WeiFields
  body: string
}

export interface WeiyunSharePage {
  folders: WeiObject[]
  files: WeiObject[]
  more: boolean
  permitted: boolean
}

const weiOrigin = 'https://share.weiyun.com'
const weiUnavailable = '微云暂未开放该分享目录，请在官网查看'
const weiInvalid = '微云目录信息不完整，请刷新后重试'

function weiResponse(value: Object): WeiObject {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) throw new Error(weiInvalid)
  return value as WeiObject
}

function weiRows(value: Object): WeiObject[] {
  if (value === undefined || value === null) return []
  if (!Array.isArray(value)) throw new Error(weiInvalid)
  return (value as Object[]).map((v: Object) => weiResponse(v))
}

function weiStatus(value: Object): void {
  if (value === undefined || value === null || Number(value) === 0) return
  const code = Number(value)
  if (code === -30018) throw new Error('请核对微云分享提取码')
  if ([-2022, -30017, -110001].includes(code)) throw new Error('微云分享已失效或被取消')
  throw new Error(weiUnavailable)
}

export class WeiyunShare {
  readonly page: string
  private readonly key: string
  private readonly pass: string
  private readonly pageSize: number = 100
  private csrf: string = ''

  constructor(key: string, pass: string) {
    if (!/^[A-Za-z0-9_-]{1,128}$/.test(key) || !/^[A-Za-z0-9_-]{0,32}$/.test(pass)) {
      throw new Error('请核对微云分享地址与提取码')
    }
    this.key = key
    this.pass = pass
    this.page = weiOrigin + '/' + key
  }

  // Echo only the guest page's own request token on the same fixed origin.
  // No constant fallback, user cookie or shared browser state is used.
  accept(name: string, value: string): void {
    if (name === 'wyctoken' && /^\d{1,32}$/.test(value)) this.csrf = value
  }

  request(folder: string, start: number, view: boolean): WeiyunShareRequest {
    if (folder && !/^[a-zA-Z0-9_.=-]{1,256}$/.test(folder)) throw new Error(weiInvalid)
    const command = view ? 'WeiyunShareView' : 'WeiyunShareDirList'
    const args: WeiObject = { 'share_key': this.key, 'share_pwd': this.pass }
    if (view) {
      args['browser'] = 'chrome'
      args['os_info'] = 'web'
    } else {
      args['dir_key'] = folder
      args['dir_name'] = ''
      args['get_type'] = 0
      args['start'] = start
      args['count'] = this.pageSize
      args['sort_field'] = 0
      args['get_abstract_url'] = true
    }
    const cmd = view ? 12002 : 12031
    const header: WeiObject = { 'seq': Math.floor(Date.now() / 1000), 'cmd': cmd, 'type': 1, 'user_flag': 0,
      'appid': 30013, 'version': 3, 'major_version': 3, 'minor_version': 3, 'fix_version': 3 }
    const language: WeiObject = { 'language_type': 2052, 'language': 'zh', 'def_language': 'zh' }
    const ext: WeiObject = { 'language_info': language }
    const req: WeiObject = { 'ext_req_head': ext }
    req['.weiyun.' + command + 'MsgReq_body'] = args
    const body: WeiObject = { 'ReqMsg_body': req }
    const envelope: WeiFields = { 'req_header': JSON.stringify(header), 'req_body': JSON.stringify(body) }
    const headers: WeiFields = { 'Origin': weiOrigin, 'Referer': weiOrigin + '/', 'Content-Type': 'application/json' }
    let url = weiOrigin + '/webapp/json/weiyunShareNoLogin/' + command + '?refer=chrome_windows&cmd=' + cmd
    if (this.csrf) {
      url += '&g_tk=' + this.csrf
      headers['Cookie'] = 'wyctoken=' + this.csrf
    }
    return { url, headers, body: JSON.stringify(envelope) }
  }

  result(reply: WeiObject, start: number, view: boolean): WeiyunSharePage {
    weiStatus(reply['ret'] ?? reply['retcode'] ?? reply['code'])
    const data = weiResponse(reply['data'] ?? reply['result'])
    const rsp = weiResponse(data['rsp_header'])
    weiStatus(rsp['retcode'])
    const content = weiResponse(weiResponse(data['rsp_body'])['RspMsg_body'])
    const name = 'weiyun.' + (view ? 'WeiyunShareView' : 'WeiyunShareDirList') + 'MsgRsp_body'
    const row = weiResponse(content['.' + name] ?? content[name] ?? content)
    weiStatus(row['retcode'])
    if (row['share_key'] && row['share_key'] !== this.key) throw new Error(weiInvalid)
    if (row['need_pwd'] === true || Number(row['need_pwd']) === 1) throw new Error('请核对微云分享提取码')
    if (!Array.isArray(row['dir_list']) && !Array.isArray(row['file_list'])) throw new Error(weiUnavailable)
    const folders = weiRows(row['dir_list'])
    const files = weiRows(row['file_list'])
    const count = files.length + folders.length
    const total = Number(row['total_count'])
    const more = row['has_more'] !== undefined ? row['has_more'] === true || Number(row['has_more']) === 1 :
      Number.isSafeInteger(total) && total >= 0 ? start + count < total : count >= this.pageSize
    if (!view && !count && more) throw new Error(weiInvalid)
    return { folders, files, more, permitted: publicAllowed(data) && publicAllowed(row) }
  }
}
