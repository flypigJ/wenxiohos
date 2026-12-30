// AGPL-3.0-only. Restrict manual share saves to the two official dispatchers.
// The selected account is rechecked at each write, each poll and each reply.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { AccountStore } from '../AccountStore'
import { restoreAllowed } from '../ContentLinks'
import { copyEntryKey } from '../Files'
import { unpackShare } from '../ShareCodec'
import { Fields, Json, Login, RestoreRequest, field, record } from './Protocol'

const SAVE_123 = '/b/api/restful/goapi/v1/file/copy/save'
const SAVE_MOBILE = 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IBatchOprTask/'
const EXPIRED = '登录已过期，请重新登录'
const INVALID = '分享文件已变化，请刷新后重试'
const UNKNOWN = '未确认转存结果，请先刷新目标目录核对'

export function checkRestoreSelection(request: RestoreRequest, platform: string): void {
  if (request.platform !== platform || !/^[a-zA-Z0-9_-]{1,256}$/.test(request.shareId) ||
    request.shareId === '0' || !request.items.length || request.items.length > 500 ||
    /[\x00-\x1f\x7f]/.test(request.code) || request.code.length > 128) throw new Error(INVALID)
  const ids = new Set<string>()
  const names = new Set<string>()
  for (const item of request.items) {
    const name = item.name.normalize('NFC').toLowerCase()
    const key = copyEntryKey(platform, item)
    if (item.restoreBlocked || item.readOnly || item.space || (item.spaceId && item.spaceId !== '0') ||
      !item.id || typeof item.folder !== 'boolean' ||
      !name.trim() || /[\/\\\x00-\x1f\x7f]/.test(name) || name === '.' || name === '..' ||
      !Number.isSafeInteger(item.bytes) || item.bytes < 0 || names.has(name) || ids.has(key)) throw new Error(INVALID)
    ids.add(key)
    names.add(name)
  }
}

export function restoreFlags(row: Json, mobile: boolean): void {
  for (const key of ['resultCode', 'code', 'errorCode', 'error_code', 'errno']) {
    if (row[key] === undefined) continue
    const code = field(row, [key])
    if (code === '401' || (!mobile && code === '20101') || (mobile && ['1809111401', '200000401', '200000413',
      '1909011501', '200050432', '1010010002', '200000415', '04000005', '01000003', '01000002', '04510001']
      .includes(code))) throw new Error(EXPIRED)
    if (code === '429' || !mobile && code === '100011') throw new Error('网盘请求过于频繁，请稍后核对目标目录')
    if (!/^0+$/.test(code) && !(mobile && code === '200' && (key === 'resultCode' || key === 'code'))) {
      throw new Error('网盘拒绝转存，请检查授权和目标目录')
    }
  }
  if ((!mobile && !restoreAllowed(row)) || row['error'] ||
    (row['success'] !== undefined && !['1', 'true'].includes(String(row['success'])))) {
    throw new Error('网盘未完成转存，请核对目标目录')
  }
}

function restoreJson(raw: string): Json {
  try {
    // Keep long task and result IDs exact across both protocol envelopes.
    return record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (part: string) => /^\d{16,}$/.test(part) ? '"' + part + '"' : part)) as Object)
  } catch { throw new Error(UNKNOWN) }
}

export class RestoreTransport {
  private readonly login: Login
  private readonly serviceId: string
  private closed: boolean = false
  private session?: rcp.Session

  constructor(login: Login, serviceId: string = '') {
    this.login = login
    this.serviceId = serviceId
  }

  close(): void {
    this.closed = true
    try { this.session?.cancel() } catch {}
  }

  check(): void {
    if (this.closed) throw new Error('转存已停止，请核对目标目录')
    const bound = AccountStore.restoreBound(this.login, this.serviceId)
    if (bound === false) throw new Error('目标账号已变更，请重新选择')
    if (bound === true) return
    const current = AccountStore.active(this.login.platform)
    if (!AccountStore.valid(this.login) || !this.login.access ||
      (current ? current.access !== this.login.access || current.cookie !== this.login.cookie :
      !(this.login.cookie && AccountStore.legacy(this.login.platform)))) {
      throw new Error('账号已变更，请重新进入网盘')
    }
  }

  private async send(url: string, headers: Fields, body?: string): Promise<Json> {
    this.check()
    if (this.session || !await AccountStore.confirm(this.login)) throw new Error('账号已变更，请重新进入网盘')
    this.check()
    if (Object.keys(headers).some((k: string) => /[\x00-\x1f\x7f]/.test(headers[k]))) throw new Error('账号信息无效')
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 20000 } }
    } })
    this.session = session
    try {
      const request = new rcp.Request(url, body === undefined ? 'GET' : 'POST', headers, body)
      const chunks: ArrayBuffer[] = []
      let size = 0
      request.destination = (data: ArrayBuffer): void => {
        if (this.closed || size > 1048576 || !data.byteLength) return
        size += data.byteLength
        if (size <= 1048576) chunks.push(data)
        else {
          try { session.cancel(request) } catch {}
        }
      }
      let res: rcp.Response
      try { res = await session.fetch(request) } catch {
        this.check()
        throw new Error(UNKNOWN)
      }
      this.check()
      if (res.statusCode === 401) throw new Error(EXPIRED)
      if (res.statusCode !== 200 || size < 2 || size > 1048576) throw new Error(UNKNOWN)
      const reply = new Uint8Array(size)
      let pos = 0
      for (const part of chunks) {
        reply.set(new Uint8Array(part), pos)
        pos += part.byteLength
      }
      let raw = util.TextDecoder.create('utf-8').decodeToString(reply).trim()
      const mobile = this.login.platform === 'c139'
      if (mobile && !raw.startsWith('{')) {
        try { raw = await unpackShare(raw, true) } catch { throw new Error(UNKNOWN) }
      }
      const response = restoreJson(raw)
      restoreFlags(response, mobile)
      if (!mobile && field(response, ['code']) !== '0') throw new Error(UNKNOWN)
      const data = record(response['data'])
      restoreFlags(data, mobile)
      if (!mobile) {
        // A conflicting outer ID cannot validate a different nested task or
        // promote an unconfirmed copy into a cleanup receipt.
        for (const key of ['taskID', 'taskId', 'srcId', 'srcType', 'parentFileID', 'parentFileId', 'newFileId']) {
          if (response[key] !== undefined && (!field(response, [key]) ||
            field(response, [key]) !== field(data, [key]))) throw new Error(UNKNOWN)
        }
      }
      this.check()
      return data
    } finally {
      this.session = undefined
      try { session.close() } catch {}
    }
  }

  async pan(node: string, uuid: string, body: string, task: string = ''): Promise<Json> {
    if (this.login.platform !== 'pan123' || this.login.cookie || /\s/.test(this.login.access) ||
      !/^[a-zA-Z0-9]{1,63}$/.test(node) || !/^[a-fA-F0-9]{32}$/.test(uuid) ||
      (!!body === !!task) || (task && !/^[a-zA-Z0-9_-]{1,256}$/.test(task))) throw new Error(INVALID)
    const headers: Fields = { 'Authorization': 'Bearer ' + this.login.access, 'LoginUuid': uuid, 'platform': 'web',
      'User-Agent': 'Dart/3.12 (dart:io)' }
    if (body) headers['Content-Type'] = 'application/json;charset=UTF-8'
    const path = SAVE_123 + (task ? '/get?taskID=' + encodeURIComponent(task) : '')
    return this.send('https://' + node + '.mshare.123pan.cn' + path, headers, body || undefined)
  }

  async mobile(auth: string, signature: string, body: string, create: boolean): Promise<Json> {
    if (this.login.platform !== 'c139' || !this.login.cookie || !/^Basic [A-Za-z0-9+/]+={0,2}$/.test(auth) ||
      !signature || !body) throw new Error(INVALID)
    const headers: Fields = { 'Authorization': auth, 'mcloud-sign': signature, 'hcy-cool-flag': '1',
      'Accept-Encoding': 'identity', 'x-deviceinfo': '||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||',
      'x-huawei-channelsrc': '10245500', 'x-mm-source': '0002', 'Content-Type': 'application/json;charset=UTF-8',
      'User-Agent': 'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36',
      'Origin': 'https://yun.139.com', 'Referer': 'https://yun.139.com/', 'Accept': 'application/json, text/plain, */*' }
    const path = create ? 'createOuterLinkBatchOprTask' : 'queryBatchOprTaskDetail'
    return this.send(SAVE_MOBILE + path, headers, body)
  }
}
