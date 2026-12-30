// AGPL-3.0-only. Personal-space transfers from lib/data/providers/uploads/weiyun_upload.dart.
import { taskpool, util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { Json, Login, field } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { cookieValue } from '../drives/Session'
import { Weiyun } from '../drives/Weiyun'
import { MAX_PART, UploadFile, validName } from './UploadFile'
import { ObjectSender, UploadState } from './ObjectUpload'
import { UploadParts } from './UploadParts'
import { weiyunCheckpoint } from './WeiyunUploadHash'

const WY_BLOCK = 1024 * 1024

@Concurrent
function wyBlock(state: ArrayBuffer, data: ArrayBuffer, count: number): ArrayBuffer {
  return weiyunCheckpoint(state, data, count)
}

function wyHex(bytes: ArrayBuffer): string {
  if (bytes.byteLength !== 20) throw new Error('checksum')
  let text = ''
  for (const b of new Uint8Array(bytes)) text += b.toString(16).padStart(2, '0')
  return text
}

async function weiyunPlan(file: UploadFile): Promise<Json> {
  const digest = hash.createHash('sha1')
  const initial: number[] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]
  let state = new ArrayBuffer(20)
  const view = new DataView(state)
  for (let i = 0; i < initial.length; i++) view.setUint32(4 * i, initial[i], true)
  const last = file.size > 0 ? (file.size - 1) % WY_BLOCK + 1 : 0
  const tail = last > 0 ? (last - 1) % 128 + 1 : 0
  const blocks: Json[] = []
  let checkData = ''
  for (let offset = 0; offset < file.size; offset += WY_BLOCK) {
    const length = Math.min(file.size - offset, WY_BLOCK)
    const data = await file.read(offset, length)
    if (data.byteLength !== length) throw new Error('changed')
    digest.update(data)
    const finalBlock = offset + length === file.size
    const count = finalBlock ? length - tail : length
    // TaskPool transfers ownership. Consume the digest and final bytes first.
    if (finalBlock) checkData = new util.Base64Helper().encodeToStringSync(new Uint8Array(data.slice(count)))
    if (count > 0) state = await taskpool.execute(wyBlock, state, data, count) as ArrayBuffer
    if (!finalBlock) blocks.push({ 'offset': offset, 'size': length, 'sha': wyHex(state) })
    file.checking(offset + length)
  }
  await file.unchanged()
  const full = digest.digest().toLowerCase()
  if (!/^[a-f0-9]{40}$/.test(full)) throw new Error('checksum')
  blocks.push({ 'offset': file.size - last, 'size': last, 'sha': full })
  return { 'block_size': WY_BLOCK, 'check_sha': wyHex(state), 'check_data': checkData, 'block_info_list': blocks }
}

function wyFailure(error: Error): Error {
  if (/登录已过期|请重新登录/.test(error.message)) return new Error('login')
  if (/账号已变更|登录状态已变更/.test(error.message)) return new Error('account')
  if (['space', 'login', 'account', 'cancel', 'stopped', 'copy-wifi'].includes(error.message)) return error
  return new Error('reply')
}

function wyNumber(value: Object | undefined, fallback: number = -1): number {
  if (value === undefined && fallback >= 0) return fallback
  if (typeof value !== 'number' && (typeof value !== 'string' || !/^\d{1,16}$/.test(value))) throw new Error('reply')
  const n = Number(value)
  if (!Number.isSafeInteger(n) || n < 0) throw new Error('reply')
  return n
}

function wyBoolean(value: Object | undefined): boolean {
  if (value === true || value === 1 || value === '1' || value === 'true') return true
  if (value === undefined || value === false || value === 0 || value === '0' || value === 'false') return false
  throw new Error('reply')
}

function wyTicket(value: Object | undefined, optional: boolean): string {
  if (optional && value === undefined) return ''
  if (typeof value !== 'string' || (!optional && !value) || value.length > 8192 || /[\x00-\x1f\x7f]/.test(value)) {
    throw new Error('reply')
  }
  return value
}

function wyEnvelope(name: string, cmd: number, args: Json): Json {
  const header: Json = { 'cmd': cmd, 'appid': 30013, 'major_version': 3, 'minor_version': 0,
    'fix_version': 0, 'version': 3, 'user_flag': 0 }
  const message: Json = {}
  message['weiyun.' + name + 'MsgReq_body'] = args
  const body: Json = { 'ReqMsg_body': message }
  return { 'req_header': header, 'req_body': body }
}

function wyObject(value: Object | undefined): Json {
  let data = value
  if (typeof data === 'string') {
    try {
      data = JSON.parse(data.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Json
    } catch { throw new Error('reply') }
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error('reply')
  return data as Json
}

function wySuccess(row: Json): void {
  if (wyNumber(row['ret'], 0) !== 0 || wyNumber(row['retcode'], 0) !== 0 || wyNumber(row['error_code'], 0) !== 0 ||
    wyNumber(row['errcode'], 0) !== 0 || row['error'] ||
    (row['success'] !== undefined && !wyBoolean(row['success']))) throw new Error('refused')
}

function wyResult(reply: Json, name: string, cmd: number): Json {
  wySuccess(reply)
  const keys = ['data', 'result', 'rsp_header'].filter((key: string) => reply[key] !== undefined)
  if (keys.length !== 1) throw new Error('reply')
  const env = keys[0] === 'rsp_header' ? reply : wyObject(reply[keys[0]])
  const head = wyObject(env['rsp_header'])
  wySuccess(env)
  wySuccess(head)
  if (wyNumber(head['cmd'], cmd) !== cmd) throw new Error('receipt')
  const result = wyObject(wyObject(env['rsp_body'])['RspMsg_body'])
  wySuccess(result)
  const label = 'weiyun.' + name + 'MsgRsp_body'
  const names = [label, '.' + label]
  if (name === 'PreUpload') names.push('weiyunPreUploadMsgRsp_body')
  const match = Object.keys(result).filter((key: string) => key.endsWith('MsgRsp_body'))
  if (!match.length) return result
  if (match.length !== 1 || !names.includes(match[0])) throw new Error('receipt')
  const value = wyObject(result[match[0]])
  wySuccess(value)
  if (name === 'PreUpload' && value['weiyunPreUploadMsgRsp_body'] !== undefined) {
    const nested = wyObject(value['weiyunPreUploadMsgRsp_body'])
    wySuccess(nested)
    return nested
  }
  return value
}

function wyIdentity(response: Json, file: UploadFile, parent: string, previous: string): string {
  const fields: Json[] = [response]
  if (response['common_upload_rsp'] !== undefined) fields.push(wyObject(response['common_upload_rsp']))
  let id = previous
  for (const row of fields) {
    wySuccess(row)
    if ((row['filename'] !== undefined && row['filename'] !== file.name) ||
      (row['file_name'] !== undefined && row['file_name'] !== file.name) ||
      (row['file_size'] !== undefined && wyNumber(row['file_size']) !== file.size) ||
      (row['pdir_key'] !== undefined && row['pdir_key'] !== parent)) throw new Error('receipt')
    if (row['file_id'] === undefined) continue
    const reference = field(row, ['file_id'])
    if (!/^[A-Za-z0-9_-]{1,256}$/.test(reference) || reference === '0' ||
      (typeof row['file_id'] === 'number' && !Number.isSafeInteger(Number(reference))) ||
      (id && id !== reference)) throw new Error('receipt')
    id = reference
  }
  return id
}

interface WyRange { start: number, end: number }

// Maintain disjoint, sorted half-open intervals. Consecutive server offsets
// are the normal case and need only a single interval for the whole file.
function wyReserve(ranges: WyRange[], start: number, end: number): void {
  let low = 0
  let high = ranges.length
  while (low < high) {
    const middle = Math.floor((low + high) / 2)
    if (ranges[middle].start < start) low = middle + 1
    else high = middle
  }
  const before = ranges[low - 1]
  const after = ranges[low]
  if ((before && before.end > start) || (after && end > after.start)) throw new Error('range')
  if (before && before.end === start) {
    before.end = end
    if (after && after.start === end) {
      before.end = after.end
      ranges.splice(low, 1)
    }
  } else if (after && after.start === end) after.start = start
  else ranges.splice(low, 0, { start, end })
}

export class WeiyunUpload {
  readonly reader: Weiyun
  private readonly parent: string
  private readonly csrf: string
  private readonly send: ObjectSender

  constructor(login: Login, parent: string, send: ObjectSender) {
    if (login.platform !== 'weiyun' || !login.cookie || !login.access || /[\x00-\x1f\x7f]/.test(login.access)) throw new Error('login')
    const token = cookieValue(login.access, 'wyctoken')
    if (!/^[a-zA-Z0-9_-]{1,128}$/.test(token)) throw new Error('login')
    if (!/^[a-zA-Z0-9_-]{1,256}$/.test(parent)) throw new Error('space')
    this.csrf = token
    this.parent = parent
    this.send = send
    this.reader = new Weiyun(login, new DriveTransport(login))
  }

  async folder(name: string): Promise<string> {
    if (!validName(name)) throw new Error('name')
    try { return await this.reader.uploadFolder(this.parent, name) }
    catch (error) { throw wyFailure(error as Error) }
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    if (!validName(file.name)) throw new Error('name')
    if (!Number.isSafeInteger(file.size) || file.size < 1 || file.size > MAX_PART * 10000) throw new Error('large')
    await state.checkAccount()
    const request = await weiyunPlan(file)
    await state.checkAccount()
    let target: Json
    try { target = await this.reader.uploadTarget(this.parent) } catch (err) {
      state.check()
      throw wyFailure(err as Error)
    }
    const parent = field(target, ['pdir_key'])
    target['file_size'] = file.size
    target['filename'] = file.name
    target['file_exist_option'] = 2
    target['use_mutil_channel'] = true
    request['common_upload_req'] = target
    request['upload_scr'] = 0
    request['channel_count'] = 1
    await state.vacant(file)
    await state.checkAccount()
    // PreUpload may itself complete the file. Do not retry a lost receipt.
    state.submitted = true
    let raw: Json
    try { raw = await this.reader.preUpload(wyEnvelope('PreUpload', 247120, request)) } catch (err) {
      state.check()
      throw wyFailure(err as Error)
    }
    await state.checkAccount()
    const pre = wyResult(raw, 'PreUpload', 247120)
    let id = wyIdentity(pre, file, parent, '')
    const instant = wyBoolean(pre['file_exist'])
    const status = wyNumber(pre['upload_state'], 0)
    if (instant || status === 2) {
      if (!id || (status !== 0 && status !== 2) ||
        (pre['uploaded_data_len'] !== undefined && wyNumber(pre['uploaded_data_len']) !== file.size)) throw new Error('receipt')
      return id
    }
    const key = wyTicket(pre['upload_key'], false)
    let ex = wyTicket(pre['ex'], true)
    let completed = wyNumber(pre['uploaded_data_len'], 0)
    if (!Array.isArray(pre['channel_list']) || status > 1 || completed >= file.size) throw new Error('reply')
    const channels = pre['channel_list'] as Json[]
    if (!channels.length || channels.length > 64) throw new Error('reply')
    state.submitted = false
    const ranges: WyRange[] = []
    let pieces = 0
    for (const initial of channels) {
      let channel = wyObject(initial)
      const channelId = wyNumber(channel['id'], 0)
      let previous = 0
      while (++pieces <= 100000) {
        await state.checkAccount()
        if (wyNumber(channel['id'], channelId) !== channelId) throw new Error('receipt')
        const offset = wyNumber(channel['offset'])
        const requested = wyNumber(channel['len'], previous) || previous
        const length = Math.min(requested, file.size - offset)
        if (length < 1 || length > MAX_PART || completed + length > file.size) throw new Error('range')
        wyReserve(ranges, offset, offset + length)
        const meta: Json = { 'id': channelId, 'offset': offset, 'len': length }
        const args: Json = { 'upload_key': key, 'ex': ex, 'channel': meta }
        const response = await UploadParts.once(state, async () => {
          if (completed + length === file.size) await state.vacant(file, id)
          const bytes = await file.readPart(offset, length)
          if (bytes.byteLength !== length) throw new Error('changed')
          const body = new rcp.MultipartForm({
            'json': JSON.stringify(wyEnvelope('UploadPiece', 247121, args)),
            'upload': { remoteFileName: 'blob', contentType: 'application/octet-stream',
              contentOrPath: { content: bytes } as rcp.FileContent }
          })
          await state.checkAccount()
          file.uploading(completed)
          state.submitted = true
          return this.send('POST',
            'https://upload.weiyun.com/ftnup_v2/weiyun?g_tk=' + this.csrf + '&cmd=247121',
            { 'Origin': 'https://www.weiyun.com', 'Referer': 'https://www.weiyun.com/disk' }, body,
            (ratio: number) => file.uploading(Math.min(file.size - 1, completed + Math.floor(length * ratio))))
        })
        await state.checkAccount()
        const piece = wyResult(wyObject(response.raw), 'UploadPiece', 247121)
        id = wyIdentity(piece, file, parent, id)
        completed += length
        if (piece['uploaded_data_len'] !== undefined && wyNumber(piece['uploaded_data_len']) !== completed) throw new Error('receipt')
        const next = wyNumber(piece['upload_state'])
        if (next === 2) {
          if (completed !== file.size || !id) throw new Error('receipt')
          return id
        }
        if ((next !== 1 && next !== 3) || completed >= file.size) throw new Error('receipt')
        state.submitted = false
        ex = wyTicket(piece['ex'], true) || ex
        if (next === 3) break
        previous = length
        channel = wyObject(piece['channel'])
      }
      if (pieces > 100000) throw new Error('range')
    }
    throw new Error('reply')
  }
}
