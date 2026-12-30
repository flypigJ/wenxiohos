// AGPL-3.0-only. Follows the self-conversation route in quark_playback.dart.
// The selected personal-drive fid is the only permissible attachment. No
// recipient, remote endpoint or credential can be supplied by the share.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { DriveFile, DriveSource, QuarkMetadata, ticketLength } from './Files'
import { providerContent, publicAllowed } from './ContentLinks'
import { Json, record } from './drives/Protocol'

const CONVERSATIONS = 'https://drive-social-api.quark.cn/1/clouddrive/chat/conv'
const QUERY = '?pr=ucpro&fr=pc&sys=win32&ve=3.19.0'
const FILE = 'https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2'
const API_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'quark-cloud-drive/3.23.1 Chrome/112.0.5615.165 Electron/24.1.3 Safari/537.36 AppVersion/3.23.1'
const FAST_AGENT = 'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36'
const unavailable = '夸克快传暂不可用'
const expired = '登录已过期，请重新登录'
const denied = '夸克不允许下载此文件'
const limited = '请求过于频繁，请稍后重试'

function identifier(value: Object | undefined): string {
  if (typeof value !== 'string' && (typeof value !== 'number' || !Number.isSafeInteger(value))) return ''
  const text = String(value)
  return text !== '0' && text.toLowerCase() !== 'null' && /^[a-zA-Z0-9_-]{1,512}$/.test(text) ? text : ''
}

// Message metadata can be either an object or a JSON string. In particular
// a numeric store_msg_id can be larger than Number.MAX_SAFE_INTEGER.
function parse(raw: string): Object {
  if (!raw || raw.length > 8 * 1024 * 1024) throw new Error(unavailable)
  const text = raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
    (part: string) => /^\d{16,}$/.test(part) ? '"' + part + '"' : part)
  return JSON.parse(text) as Object
}

// Some API responses quote a known metadata container twice. Never look
// inside free-form message text or treat corrupt history as an empty list.
function unpack(value: Object | undefined): Object | undefined {
  let current = value
  for (let i = 0; i < 2 && typeof current === 'string'; i++) {
    if (current.length > 128 * 1024) throw new Error(unavailable)
    current = parse(current)
  }
  if (typeof current === 'string') throw new Error(unavailable)
  return current
}

function object(value: Object | undefined, selected: boolean = false): Json {
  if (value === undefined || value === null || value === '') return {}
  // A quoted empty optional field cannot identify a different file. Only
  // accept it after an explicit fid match, never as evidence of empty history.
  if (selected && value === '""') return {}
  const decoded = unpack(value)
  if (selected && decoded === null) return {}
  return record(decoded)
}

function rows(value: Object | undefined): Json[] {
  if (!Array.isArray(value) || value.length > 5000) throw new Error(unavailable)
  return (value as Object[]).map((item: Object) => record(unpack(item)))
}

interface FileMatch {
  mentions: boolean
  conflict: boolean
  attachment: boolean
  allowed: boolean
}

function match(row: Json, fid: string): FileMatch {
  const selected = identifier(row['fid']) === fid
  if (selected && !publicAllowed(row)) throw new Error(denied)
  const extra = object(row['extra'], selected)
  const custom = object(extra['custom_extra'], selected)
  const attached = object(custom['file'], selected)
  const identified = selected || identifier(attached['fid']) === fid
  // A boolean file marker has no nested metadata. A real file object
  // still has to agree with all other IDs and permission flags.
  const file: Json = identified && row['file'] === true ? {} : object(row['file'], identified)
  let mentions = false
  let conflict = false
  for (const item of [row, file, attached]) {
    if (item['fid'] === undefined || item['fid'] === null) continue
    if (identifier(item['fid']) === fid) mentions = true
    else conflict = true
  }
  return { mentions, conflict, attachment: identifier(attached['fid']) === fid,
    allowed: [row, file, extra, custom, attached].every(publicAllowed) }
}

function one(value: Object, fid: string): Json {
  const decoded = unpack(value)
  const items = Array.isArray(decoded) ? rows(decoded) : [record(decoded)]
  const matches = items.filter((row: Json) => {
    if (items.length === 1 && !publicAllowed(row)) throw new Error(denied)
    const info = match(row, fid)
    const selected = !info.conflict && (info.mentions || items.length === 1)
    if ((selected || info.mentions) && !info.allowed) throw new Error(denied)
    return selected
  })
  if (matches.length !== 1) throw new Error(unavailable)
  return matches[0]
}

function own(row: Json, conversation: string): boolean {
  for (const key of ['conversation_type', 'conv_type']) {
    if (row[key] !== undefined && row[key] !== null && String(row[key]) !== '3') return false
  }
  return row['conversation_id'] === undefined || identifier(row['conversation_id']) === conversation
}

function receiptId(row: Json): string {
  for (const key of ['store_msg_id', 'msg_id', 'id']) {
    const value = row[key]
    if (value !== undefined && value !== null && value !== '') return identifier(value)
  }
  return ''
}

function localId(): string {
  const random = Number.parseInt(util.generateRandomUUID(true).slice(0, 8), 16) % 1000000
  return Date.now().toString() + random.toString().padStart(6, '0')
}

export class QuarkFast {
  private client?: rcp.Session
  private stopped: boolean = false
  private stage: string = 'conversation'
  private readonly cookie: string
  private readonly current: () => boolean

  constructor(cookie: string, current: () => boolean) {
    this.cookie = cookie.split(';').map((v: string) => v.trim())
      .filter((v: string) => /^__(?:pus|puus|pugs|puuid)=[!-~]+$/.test(v)).join('; ')
    this.current = current
  }

  // Only a fixed stage may cross into the ordinary download record.
  get reason(): string { return this.stage }

  close(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  private check(): void {
    if (this.stopped || !this.current()) throw new Error('账号已变更或下载已停止')
  }

  private async post(path: string, body: Json): Promise<Object> {
    this.check()
    if (!this.client) throw new Error(unavailable)
    const url = path === 'download' ? FILE : CONVERSATIONS + path + QUERY
    const headers: Record<string, string> = { 'Cookie': this.cookie, 'User-Agent': API_AGENT,
      'Content-Type': 'application/json;charset=UTF-8', 'Origin': 'https://pan.quark.cn', 'Referer': 'https://pan.quark.cn/' }
    const response = await this.client.fetch(new rcp.Request(url, 'POST', headers, JSON.stringify(body)))
    this.check()
    const status = response.statusCode
    if (status === 401) throw new Error(expired)
    if (status === 403) throw new Error(denied)
    if (status === 429) throw new Error(limited)
    const result = record(parse(response.toString() ?? ''))
    const code = String(result['code'])
    if (String(result['status']) === '401' || code === '31001' || code === '401') throw new Error(expired)
    if (String(result['status']) === '403' || code === '403') throw new Error(denied)
    if (String(result['status']) === '429' || code === '429') throw new Error(limited)
    if (!publicAllowed(result)) throw new Error(denied)
    if (status !== 200 || code !== '0' || result['success'] === false ||
      (result['status'] !== undefined && String(result['status']) !== '200')) throw new Error(unavailable)
    const data = unpack(result['data'])
    if (!data || typeof data !== 'object') throw new Error(unavailable)
    if (!publicAllowed(data)) throw new Error(denied)
    return data
  }

  private async conversation(): Promise<string> {
    const data = record(await this.post('/list', { 'order_field': 'msg_pos', 'order': 'desc',
      'size': 50, 'fetch_own_conversation': 1, 'fetch_user_count': 1 }))
    const mine = rows(data['conversations']).filter((row: Json) =>
      String(row['conv_type'] ?? row['conversation_type']) === '3')
    if (mine.length !== 1) throw new Error(unavailable)
    const row = mine[0]
    const id = identifier(row['conversation_id'] ?? row['id'])
    if (!id || !own(row, id)) throw new Error(unavailable)
    if (!publicAllowed(row)) throw new Error(denied)
    return id
  }

  private async message(conversation: string, file: DriveFile, create: boolean): Promise<string> {
    this.stage = 'history'
    const data = record(await this.post('/msg/list', { 'conversation_id': conversation,
      'conversation_type': 3, 'size': 50, 'order': 'desc' }))
    const messages = rows(data['msgs'])
    this.stage = 'message'
    if (!own(data, conversation)) throw new Error(unavailable)
    let seen = false
    let existing = ''
    for (const row of messages) {
      if (identifier(row['conversation_id']) !== conversation) continue
      const info = match(row, file.id)
      if (!info.mentions) continue
      seen = true
      if (!info.allowed) throw new Error(denied)
      if (!existing && !info.conflict && info.attachment && String(row['conversation_type'] ?? row['conv_type']) === '3' &&
        own(row, conversation)) {
        existing = identifier(row['store_msg_id'])
      }
    }
    if (existing) return existing
    // A matching but unusable record is not permission to send it again.
    if (seen || !create) throw new Error(unavailable)
    this.stage = 'send'
    const extra: Json = { 'group_id': localId(), 'device_model': 'HarmonyOS', 'local_msg_id': localId() }
    const row: Json = { 'fid': file.id, 'content': file.name, 'client_extra': extra }
    const target: Json = { 'merge_file': 0, 'conversation_id': conversation, 'conversation_type': 3, 'file_list': [row] }
    const sent = record(await this.post('/msg/batch_send', { 'conversations': [target], 'return_msg_as_list': 1 }))
    const receipt = one(sent['send_msg_list'] ?? sent, file.id)
    const id = receiptId(receipt)
    if (!id || !own(sent, conversation) || !own(receipt, conversation)) throw new Error(unavailable)
    return id
  }

  async resolve(file: DriveFile, create: boolean): Promise<DriveSource | undefined> {
    this.check()
    if (!/(?:^|; )__pus=/.test(this.cookie) || !/(?:^|; )__puus=/.test(this.cookie) ||
      !identifier(file.id) || !file.name || /[\x00-\x1f]/.test(file.name) || file.downloadBlocked ||
      file.folder || file.space || file.readOnly) return undefined
    try {
      this.client = rcp.createSession({ requestConfiguration: {
        transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
      } })
      const conversation = await this.conversation()
      const id = await this.message(conversation, file, create)
      this.stage = 'token'
      const data = record(await this.post('/file/acquire_dl_token', { 'conversation_id': conversation,
        'conversation_type': 3, 'msg_id': id }))
      const token = data['token']
      if (!own(data, conversation) || typeof token !== 'string' || !token || token.length > 32768 ||
        token.toLowerCase() === 'null' || /[\s\x00-\x1f\x7f]/.test(token)) return undefined
      this.stage = 'ticket'
      const reply = await this.post('download', { 'fids': [file.id], 'token': token })
      const item = one(Array.isArray(reply) ? reply : record(reply)['data'] ?? reply, file.id)
      this.stage = 'origin'
      const primary = item['download_url']
      const url = primary === '' || primary === undefined || primary === null ? item['url'] : primary
      if (typeof url !== 'string' || !providerContent(url, ['drive.quark.cn']) ||
        !/^https:\/\/[a-z0-9.-]+\.drive\.quark\.cn(?::443)?\//i.test(url)) return undefined
      this.stage = 'size'
      const bytes = ticketLength(item as QuarkMetadata, file, true)
      if (!bytes) return undefined
      this.check()
      this.stage = ''
      return { url, bytes, fast: true, headers: { 'User-Agent': FAST_AGENT, 'Referer': 'https://pan.quark.cn/',
        'Origin': 'https://pan.quark.cn', 'Cookie': this.cookie.split('; ').filter((v: string) => !v.startsWith('__puuid=')).join('; ') } }
    } catch (err) {
      this.check()
      const reason = (err as Error).message
      if (reason === expired || reason === denied || reason === limited) throw new Error(reason)
      return undefined
    } finally {
      this.client?.close()
      this.client = undefined
      this.stopped = true
    }
  }
}
