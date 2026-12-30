// AGPL-3.0-only. Interoperability with the personal-space web client in
// lib/data/providers/uploads/tianyi_upload.dart. All session material is
// short lived. Each control request has its own encrypted parameter block.
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { field, Fields, Json, Login, query, record } from '../drives/Protocol'
import { contentMd5 } from '../Files'
import { DriveTransport } from '../drives/Transport'
import { Tianyi } from '../drives/Tianyi'
import { ObjectSender, UploadState } from './ObjectUpload'
import { UploadParts } from './UploadParts'
import { RapidFile, UploadFile, validName, wireMd5 } from './UploadFile'

const SLICE = 10 * 1024 * 1024
const SERVICE = 'https://upload.cloud.189.cn'
const BEGIN = '/person/initMultiUpload'
const ADDRESS = '/person/getMultiUploadUrls'
const COMMIT = '/person/commitMultiUploadFile'
const CLIENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'
const RAPID_APP = '8025431004'
const RAPID_CLIENT = 'clientType=TELEPC&version=6.2&channelId=web_cloud.189.cn'
const RAPID_API = 'https://api.cloud.189.cn'
const RAPID_CREATE = RAPID_API + '/createUploadFile.action'
const RAPID_COMMIT = SERVICE + '/commitFile.action'

interface SessionInfo {
  session: string
  pk: cryptoFramework.PubKey
  cipher: string
  keyId: string
}

interface RapidSession {
  key: string
  secret: string
}

export function tianyiEndpoint(method: string, url: string): boolean {
  if (url.length > 16384 || /[\\\s#\x00-\x1f\x7f]|%(?:00|0d|0a)/i.test(url)) return false
  if (method === 'POST') return url === RAPID_CREATE + '?' + RAPID_CLIENT || url === RAPID_COMMIT + '?' + RAPID_CLIENT
  if (method === 'GET') {
    const prefix = RAPID_API + '/getSessionForPC.action?appId=' + RAPID_APP + '&accessToken='
    if (url.startsWith(prefix) && url.endsWith('&' + RAPID_CLIENT)) {
      const token = url.slice(prefix.length, -(RAPID_CLIENT.length + 1))
      return /^(?:[A-Za-z0-9._~-]|%2B|%2F|%3D|%3A){1,4096}$/.test(token)
    }
    return /^https:\/\/upload\.cloud\.189\.cn\/person\/(?:initMultiUpload|getMultiUploadUrls|commitMultiUploadFile)\?params=(?:[0-9a-f]{32})+$/.test(url)
  }
  if (method !== 'PUT' || !/^https:\/\/(?:[a-z0-9][a-z0-9-]{0,62}\.){1,6}cloud\.189\.cn\/[^?#]+(?:\?[^#]*)?$/.test(url)) return false
  try {
    const decoded = decodeURIComponent(url)
    // A data part must not be relayed to a control endpoint, even if that
    // endpoint is otherwise a valid HTTPS service with the same domain.
    if (decoded.startsWith(RAPID_API + '/') || decoded.split('?')[0] === RAPID_COMMIT) return false
    if (/[\x00-\x1f\x7f\\]|\/\.\.?(?:\/|$)|[?&](?:sessionkey|cookie|access_token|authorization)=/i.test(decoded)) return false
  } catch { return false }
  return true
}

function skyBytes(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
}

function skyHex(bytes: Uint8Array): string {
  let out = ''
  for (let i = 0; i < bytes.length; i++) out += bytes[i].toString(16).padStart(2, '0')
  return out
}

async function skyMac(secret: string, text: string): Promise<string> {
  const hmac = cryptoFramework.createMac('SHA1')
  await hmac.init(await cryptoFramework.createSymKeyGenerator('HMAC').convertKey({ data: skyBytes(secret) }))
  await hmac.update({ data: skyBytes(text) })
  return skyHex((await hmac.doFinal()).data)
}

function skyJson(raw: string): Json {
  try {
    return record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object)
  } catch { throw new Error('reply') }
}

function skyBase64(md5: string): string {
  if (!/^[0-9a-f]{32}$/i.test(md5)) throw new Error('checksum')
  const part = new Uint8Array(16)
  for (let i = 0; i < 16; i++) part[i] = parseInt(md5.slice(i * 2, i * 2 + 2), 16)
  return new util.Base64Helper().encodeToStringSync(part)
}

function skyHeaders(raw: string, checksum: string, size: number): Fields {
  if (raw.length > 8192 || /[\r\n]/.test(raw)) throw new Error('host')
  const headers: Fields = {}
  if (!raw) return headers
  let text: string
  try { text = decodeURIComponent(raw) } catch { throw new Error('host') }
  const seen = new Set<string>()
  for (const pair of text.split('&')) {
    if (!pair) continue
    const eq = pair.indexOf('=')
    const key = pair.slice(0, eq)
    const value = pair.slice(eq + 1)
    const lower = key.toLowerCase()
    if (eq < 1 || seen.has(lower) || !/^(?:content-md5|content-length|content-type|date|authorization|x-(?:oss|amz|ctyun|cos|obs|189)-[a-z0-9-]{1,48})$/.test(lower) ||
      !/^[\x20-\x7e]+$/.test(value) || (lower === 'authorization' && /^(?:Bearer|Basic)\s/i.test(value))) throw new Error('host')
    if ((lower === 'content-md5' && value !== checksum) || (lower === 'content-length' && value !== String(size))) {
      throw new Error('checksum')
    }
    seen.add(lower)
    if (lower !== 'content-length') headers[key] = value
  }
  return headers
}

function skyResult(reply: Json): void {
  for (const key of ['errorCode', 'res_code', 'code']) {
    const code = field(reply, [key])
    if (code === 'UserDayFlowOverLimited') throw new Error('flow')
    if (['InsufficientStorageSpace', 'InsufficientSpace', 'NotEnoughSpace'].includes(code)) throw new Error('quota')
  }
  for (const name of ['code', 'res_code', 'errorCode', 'status']) {
    if (reply[name] !== undefined && !/^(?:success|0+|200)$/i.test(field(reply, [name]))) throw new Error('refused')
  }
  if (reply['error'] || (reply['success'] !== undefined && !['true', '1'].includes(String(reply['success'])))) {
    throw new Error('refused')
  }
}

function skyReceipt(row: Json, parent: string, file: UploadFile | RapidFile, md5: string): void {
  skyResult(row)
  if ((row['parentFolderId'] !== undefined && field(row, ['parentFolderId']) !== parent) ||
    (row['fileName'] !== undefined && row['fileName'] !== file.name) ||
    (row['fileSize'] !== undefined && field(row, ['fileSize']) !== String(file.size)) ||
    (row['fileMd5'] !== undefined && field(row, ['fileMd5']).toLowerCase() !== md5)) throw new Error('receipt')
}

function rapidGrant(row: Json, name: string): string {
  skyResult(row)
  const value = row[name]
  if (typeof value !== 'string' || !/^[a-zA-Z0-9._~:+\/=-]{1,4096}$/.test(value)) throw new Error('login')
  return value
}

function rapidReceipt(row: Json, parent: string, file: RapidFile, job: string = ''): string {
  skyReceipt(row, parent, file, file.md5)
  if ((row['name'] !== undefined && row['name'] !== file.name) ||
    (row['size'] !== undefined && field(row, ['size']) !== String(file.size)) ||
    (row['md5'] !== undefined && field(row, ['md5']).toLowerCase() !== file.md5) ||
    (row['familyId'] !== undefined && field(row, ['familyId']) !== '0') ||
    (job && row['uploadFileId'] !== undefined && field(row, ['uploadFileId']) !== job)) throw new Error('receipt')
  let id = ''
  for (const key of ['fileId', 'id']) {
    if (row[key] === undefined) continue
    const value = field(row, [key])
    if (!/^[1-9]\d{0,31}$/.test(value) || (id && id !== value)) throw new Error('receipt')
    id = value
  }
  return id
}

export class TianyiUpload {
  readonly reader: Tianyi
  private readonly http: DriveTransport
  private readonly send: ObjectSender
  private readonly parent: string
  private readonly folderId: string

  constructor(login: Login, parent: string, send: ObjectSender) {
    if (login.platform !== 'tianyi' || !login.access || !login.cookie) throw new Error('login')
    if (!/^(?:0|[1-9]\d{0,31})$/.test(parent)) throw new Error('space')
    this.parent = parent
    this.folderId = parent === '0' ? '-11' : parent
    this.send = send
    this.http = new DriveTransport(login)
    this.reader = new Tianyi(login, this.http)
  }

  async folder(name: string): Promise<string> {
    if (!validName(name)) throw new Error('name')
    return this.reader.uploadFolder(this.parent, name)
  }

  // lib/data/providers/uploads/tianyi_rapid_transfer.dart exchanges a web
  // session for a short-lived PC grant. Never send the web cookie to storage.
  private async rapidSession(state: UploadState): Promise<RapidSession> {
    await state.checkAccount()
    const brief = await this.http.send({ method: 'GET', path: '/api/portal/v2/getUserBriefInfo.action?noCache=' + Date.now(),
      headers: { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' } })
    await state.checkAccount()
    const webKey = rapidGrant(brief, 'sessionKey')
    const time = String(Date.now())
    const pairs = ['sessionKey=' + webKey, 'AppKey=' + RAPID_APP, 'Timestamp=' + time]
    const signed = wireMd5(skyBytes(pairs.sort().join('&')).buffer as ArrayBuffer)
    const path = '/api/open/oauth2/getAccessTokenBySsKey.action?sessionKey=' + encodeURIComponent(webKey) + '&noCache=' + time
    const result = await this.http.send({ method: 'GET', path, headers: {
      'AppKey': RAPID_APP, 'Timestamp': time, 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/', 'Signature': signed
    } })
    await state.checkAccount()
    const token = rapidGrant(result, 'accessToken')
    const url = RAPID_API + '/getSessionForPC.action?appId=' + RAPID_APP + '&accessToken=' +
      encodeURIComponent(token) + '&' + RAPID_CLIENT
    if (!tianyiEndpoint('GET', url)) throw new Error('host')
    const reply = await this.send('GET', url, { 'Accept': 'application/json;charset=UTF-8',
      'User-Agent': CLIENT, 'X-Request-ID': util.generateRandomUUID(true) }, undefined)
    await state.checkAccount()
    const info = skyJson(reply.raw)
    return { key: rapidGrant(info, 'sessionKey'), secret: rapidGrant(info, 'sessionSecret') }
  }

  private async rapidPost(info: RapidSession, state: UploadState, commit: boolean, fields: Fields): Promise<string> {
    const url = commit ? RAPID_COMMIT : RAPID_CREATE
    const date = new Date().toUTCString()
    const path = url.slice(url.indexOf('/', 8))
    const signature = await skyMac(info.secret, 'SessionKey=' + info.key + '&Operate=POST&RequestURI=' + path + '&Date=' + date)
    const payload = query(fields).replace(/%20/g, '+')
    await state.checkAccount()
    if (state.submitted) throw new Error('receipt')
    if (commit) state.submitted = true
    const response = await this.send('POST', url + '?' + RAPID_CLIENT, {
      'SessionKey': info.key, 'Signature': signature.toUpperCase(), 'Date': date,
      'X-Request-ID': util.generateRandomUUID(true), 'Accept': 'application/json;charset=UTF-8',
      'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8', 'User-Agent': CLIENT
    }, payload)
    await state.checkAccount()
    return response.raw.trim()
  }

  async rapid(file: RapidFile, state: UploadState): Promise<string | undefined> {
    if (state.submitted) throw new Error('receipt')
    if (!validName(file.name)) throw new Error('name')
    if (!Number.isSafeInteger(file.size) || file.size <= 0 || !file.md5 || contentMd5(file.md5) !== file.md5) {
      throw new Error('checksum')
    }
    const selected: RapidFile = { name: file.name, size: file.size, md5: file.md5 }
    await state.vacantName(selected.name)
    const session = await this.rapidSession(state)
    const created = skyJson(await this.rapidPost(session, state, false, {
      'parentFolderId': this.folderId, 'fileName': selected.name, 'size': String(selected.size),
      'md5': selected.md5, 'opertype': '3', 'flag': '1', 'resumePolicy': '1', 'isLog': '0'
    }))
    const id = rapidReceipt(created, this.folderId, selected)
    const exists = field(created, ['fileDataExists'])
    // No implicit fallback on malformed, conflicting or incomplete responses.
    if (created['data'] !== undefined || !['0', '1'].includes(exists)) throw new Error('reply')
    if (exists === '0') {
      if (id) throw new Error('receipt')
      return undefined
    }
    const job = field(created, ['uploadFileId'])
    if (!/^[A-Za-z0-9_.:-]{1,256}$/.test(job) || created['fileCommitUrl'] !== RAPID_COMMIT) throw new Error('receipt')
    await state.vacantName(selected.name)
    const raw = await this.rapidPost(session, state, true, {
      'uploadFileId': job, 'opertype': '1', 'resumePolicy': '1', 'isLog': '0'
    })
    // A legacy XML receipt is only a target ID. The caller still matches the
    // refreshed name, file size and original MD5 in the chosen personal folder.
    const xml = raw.replace(/^<\?xml\s+version="1\.0"(?:\s+encoding="UTF-8")?\s*\?>\s*/i, '')
    const legacy = /^<file>\s*<id>([1-9]\d{0,31})<\/id>\s*<\/file>$/.exec(xml)
    if (legacy) {
      if (id && legacy[1] !== id) throw new Error('receipt')
      return legacy[1]
    }
    const reply = skyJson(raw)
    const outer = rapidReceipt(reply, this.folderId, selected, job)
    const inner = reply['data'] === undefined ? '' : rapidReceipt(record(reply['data']), this.folderId, selected, job)
    const echoed = outer || inner
    if ((outer && inner && outer !== inner) || (id && echoed && id !== echoed) ||
      (!echoed && !field(reply, ['res_code', 'code', 'status']) && !reply['success'])) throw new Error('receipt')
    return echoed || id
  }

  private async sessionInfo(state: UploadState): Promise<SessionInfo> {
    await state.checkAccount()
    const brief = await this.http.send({ method: 'GET', path: '/api/portal/v2/getUserBriefInfo.action?noCache=' + Date.now(),
      headers: { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' } })
    await state.checkAccount()
    skyResult(brief)
    const session = field(brief, ['sessionKey'])
    if (!/^[!-~]{1,1024}$/.test(session)) throw new Error('login')
    const info = await this.http.send({ method: 'GET', path: '/api/security/generateRsaKey.action?noCache=' + Date.now(),
      headers: { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' } })
    await state.checkAccount()
    skyResult(info)
    const keyId = field(info, ['pkId'])
    const raw = field(info, ['pubKey'])
    if (!/^[!-~]{1,256}$/.test(keyId) || !raw || raw.length > 8192) throw new Error('reply')
    const base64 = raw.replace(/-----BEGIN (?:RSA )?PUBLIC KEY-----|-----END (?:RSA )?PUBLIC KEY-----|\s/g, '')
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(base64)) throw new Error('reply')
    try {
      const der = new util.Base64Helper().decodeSync(base64)
      const algorithm = der.length < 224 ? 'RSA1024' : der.length < 360 ? 'RSA2048' : der.length < 490 ? 'RSA3072' : 'RSA4096'
      const generator = cryptoFramework.createAsyKeyGenerator(algorithm)
      const pair = raw.includes('BEGIN RSA PUBLIC KEY') ? await generator.convertPemKey(raw, null) :
        await generator.convertKey({ data: der }, null)
      return { session, pk: pair.pubKey, cipher: algorithm + '|PKCS1', keyId }
    } catch { throw new Error('reply') }
  }

  private async call(info: SessionInfo, state: UploadState, path: string, raw: string): Promise<Json> {
    await state.checkAccount()
    const date = String(Date.now())
    const secret = skyHex(cryptoFramework.createRandom().generateRandomSync(12).data)
    const aes = cryptoFramework.createCipher('AES128|ECB|PKCS7')
    const key = await cryptoFramework.createSymKeyGenerator('AES128').convertKey({ data: skyBytes(secret.slice(0, 16)) })
    await aes.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, key, null)
    const params = skyHex((await aes.doFinal({ data: skyBytes(raw) })).data)
    const url = SERVICE + path + '?params=' + params
    if (!tianyiEndpoint('GET', url)) throw new Error('host')
    const signature = await skyMac(secret, 'SessionKey=' + info.session + '&Operate=GET&RequestURI=' + path +
      '&Date=' + date + '&params=' + params)
    const rsa = cryptoFramework.createCipher(info.cipher)
    await rsa.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, info.pk, null)
    const authorized = new util.Base64Helper().encodeToStringSync((await rsa.doFinal({ data: skyBytes(secret) })).data)
    await state.checkAccount()
    // Although all three control requests use GET, commit may publish a file.
    if (path === COMMIT) state.submitted = true
    const response = await this.send('GET', url, { 'Accept': 'application/json;charset=UTF-8',
      'SessionKey': info.session, 'Signature': signature, 'X-Request-Date': date, 'X-Request-ID': util.generateRandomUUID(true),
      'EncryptionText': authorized, 'PkId': info.keyId, 'User-Agent': CLIENT }, undefined)
    await state.checkAccount()
    const result = skyJson(response.raw)
    skyResult(result)
    if (result['code'] !== 'SUCCESS') throw new Error('reply')
    return result
  }

  private async put(info: SessionInfo, state: UploadState, job: string, checksum: string, i: number,
    bytes: ArrayBuffer, tick: (ratio: number) => void, targets: Map<number, string>): Promise<void> {
    if (wireMd5(bytes).toUpperCase() !== checksum) throw new Error('changed')
    const digest = skyBase64(checksum)
    const data = await this.call(info, state, ADDRESS, 'partInfo=' + (i + 1) + '-' + digest + '&uploadFileId=' + job)
    const part = record(record(data['uploadUrls'])['partNumber_' + (i + 1)])
    skyResult(part)
    const url = field(part, ['requestURL'])
    const headers = skyHeaders(field(part, ['requestHeader']), digest, bytes.byteLength)
    if (!tianyiEndpoint('PUT', url) || url.includes(info.session) ||
      Object.keys(headers).some((key: string) => headers[key].includes(info.session))) throw new Error('host')
    const target = url.split('?')[0]
    if (targets.has(i) && targets.get(i) !== target) throw new Error('host')
    targets.set(i, target)
    await state.checkAccount()
    const response = await this.send('PUT', url, headers, bytes, tick)
    targets.delete(i)
    await state.checkAccount()
    const text = response.raw.trim()
    if (text) {
      if (!text.startsWith('{')) throw new Error('reply')
      const result = record(JSON.parse(text) as Object)
      skyResult(result)
      if (!field(result, ['code', 'status']) && !result['success']) throw new Error('reply')
    }
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    if (!validName(file.name)) throw new Error('name')
    const sums = await file.hashes(false, true, SLICE)
    const hashes = sums.blocks.map((md5: string) => md5.toUpperCase())
    if (!hashes.length || hashes.length !== Math.ceil(file.size / SLICE) || hashes.length > 10000 ||
      !/^[a-f0-9]{32}$/.test(sums.md5) || hashes.some((md5: string) => !/^[0-9A-F]{32}$/.test(md5))) throw new Error('checksum')
    const slice = hashes.length === 1 ? sums.md5 : wireMd5(skyBytes(hashes.join('\n')).buffer as ArrayBuffer)
    const digest = '&fileMd5=' + sums.md5 + '&sliceMd5=' + slice
    const info = await this.sessionInfo(state)
    await state.vacant(file)
    const name = encodeURIComponent(file.name).replace(/%20/g, '+')
    const data = record((await this.call(info, state, BEGIN, 'parentFolderId=' + this.folderId + '&fileName=' + name +
      '&fileSize=' + file.size + '&sliceSize=' + SLICE + digest))['data'])
    skyReceipt(data, this.folderId, file, sums.md5)
    const job = field(data, ['uploadFileId'])
    const existing = field(data, ['fileDataExists'])
    if (!/^[A-Za-z0-9_.:-]{1,256}$/.test(job) || !['0', '1'].includes(existing)) throw new Error('reply')
    if (existing !== '1') {
      const targets = new Map<number, string>()
      await UploadParts.send(state, file, SLICE, (i: number, bytes: ArrayBuffer, tick: (ratio: number) => void) =>
        this.put(info, state, job, hashes[i], i, bytes, tick, targets))
    }
    await state.vacant(file)
    await file.unchanged()
    file.confirming()
    const done = record((await this.call(info, state, COMMIT,
      'uploadFileId=' + job + digest + '&lazyCheck=1&opertype=3'))['data'])
    skyReceipt(done, this.folderId, file, sums.md5)
    if (done['uploadFileId'] !== undefined && field(done, ['uploadFileId']) !== job) throw new Error('receipt')
    return field(done, ['fileId'])
  }
}
