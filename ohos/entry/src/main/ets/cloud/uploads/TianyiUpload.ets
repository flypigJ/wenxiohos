// AGPL-3.0-only. Interoperability with the personal-space web client in
// lib/data/providers/uploads/tianyi_upload.dart. All session material is
// short lived. Each control request has its own encrypted parameter block.
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { field, Fields, Json, Login, record } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { Tianyi } from '../drives/Tianyi'
import { ObjectSender, UploadState } from './ObjectUpload'
import { UploadFile, validName, wireMd5 } from './UploadFile'

const SLICE = 10 * 1024 * 1024
const SERVICE = 'https://upload.cloud.189.cn'
const BEGIN = '/person/initMultiUpload'
const ADDRESS = '/person/getMultiUploadUrls'
const COMMIT = '/person/commitMultiUploadFile'
const CLIENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'

interface SessionInfo {
  session: string
  pk: cryptoFramework.PubKey
  cipher: string
  keyId: string
}

export function tianyiEndpoint(method: string, url: string): boolean {
  if (url.length > 16384 || /[\\\s#\x00-\x1f\x7f]|%(?:00|0d|0a)/i.test(url)) return false
  if (method === 'GET') {
    return /^https:\/\/upload\.cloud\.189\.cn\/person\/(?:initMultiUpload|getMultiUploadUrls|commitMultiUploadFile)\?params=(?:[0-9a-f]{32})+$/.test(url)
  }
  if (method !== 'PUT' || !/^https:\/\/(?:[a-z0-9][a-z0-9-]{0,62}\.){1,6}cloud\.189\.cn\/[^?#]+(?:\?[^#]*)?$/.test(url)) return false
  try {
    const decoded = decodeURIComponent(url)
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
  if (field(reply, ['code']) === 'InsufficientStorageSpace') throw new Error('quota')
  for (const name of ['code', 'res_code', 'errorCode', 'status']) {
    if (reply[name] !== undefined && !/^(?:success|0+|200)$/i.test(field(reply, [name]))) throw new Error('refused')
  }
  if (reply['error'] || (reply['success'] !== undefined && !['true', '1'].includes(String(reply['success'])))) {
    throw new Error('refused')
  }
}

function skyReceipt(row: Json, parent: string, file: UploadFile, md5: string): void {
  skyResult(row)
  if ((row['parentFolderId'] !== undefined && field(row, ['parentFolderId']) !== parent) ||
    (row['fileName'] !== undefined && row['fileName'] !== file.name) ||
    (row['fileSize'] !== undefined && field(row, ['fileSize']) !== String(file.size)) ||
    (row['fileMd5'] !== undefined && field(row, ['fileMd5']).toLowerCase() !== md5)) throw new Error('receipt')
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
    const hmac = cryptoFramework.createMac('SHA1')
    await hmac.init(await cryptoFramework.createSymKeyGenerator('HMAC').convertKey({ data: skyBytes(secret) }))
    await hmac.update({ data: skyBytes('SessionKey=' + info.session + '&Operate=GET&RequestURI=' + path +
      '&Date=' + date + '&params=' + params) })
    const signature = skyHex((await hmac.doFinal()).data)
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
    let result: Json
    try {
      result = record(JSON.parse(response.raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object)
    } catch { throw new Error('reply') }
    skyResult(result)
    if (result['code'] !== 'SUCCESS') throw new Error('reply')
    return result
  }

  private async put(info: SessionInfo, state: UploadState, job: string, file: UploadFile,
    checksum: string, i: number): Promise<void> {
    const start = i * SLICE
    const size = Math.min(SLICE, file.size - start)
    const bytes = await file.read(start, size)
    if (bytes.byteLength !== size || wireMd5(bytes).toUpperCase() !== checksum) throw new Error('changed')
    const digest = skyBase64(checksum)
    const data = await this.call(info, state, ADDRESS, 'partInfo=' + (i + 1) + '-' + digest + '&uploadFileId=' + job)
    const part = record(record(data['uploadUrls'])['partNumber_' + (i + 1)])
    skyResult(part)
    const url = field(part, ['requestURL'])
    const headers = skyHeaders(field(part, ['requestHeader']), digest, size)
    if (!tianyiEndpoint('PUT', url) || url.includes(info.session) ||
      Object.keys(headers).some((key: string) => headers[key].includes(info.session))) throw new Error('host')
    await state.checkAccount()
    const response = await this.send('PUT', url, headers, bytes, (ratio: number) =>
      file.uploading(Math.min(file.size - 1, start + Math.floor(ratio * size))))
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
      file.uploading(0)
      for (let i = 0; i < hashes.length; i++) await this.put(info, state, job, file, hashes[i], i)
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
