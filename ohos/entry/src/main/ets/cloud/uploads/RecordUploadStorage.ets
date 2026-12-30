// AGPL-3.0-only. Storage operations from ilanzou_upload.dart and
// feijipan_upload.dart. No provider URL, request method or callback supplied
// by a caller can change the object destination.
import { rcp } from '@kit.RemoteCommunicationKit'
import { hash } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { Fields, Json, Login, field, record } from '../drives/Protocol'
import { UploadFile, MAX_PART, wireMd5 } from './UploadFile'
import { UploadParts } from './UploadParts'
import { ObjectSender, ObjectResponse, UploadState } from './ObjectUpload'

const QINIU = 'https://upload.qiniup.com/'
const QINIU_BUCKET = 'wpanstore-lanzou'
const VOD_HOST = '1500033322.vodpro-upload.com'
const VOD_BUCKET = '9b5hmmeuqkg00qf'

interface QiniuPart {
  partNumber: number
  etag: string
}

export function recordFlags(row: Json): void {
  for (const key of ['success', 'state', 'ok']) {
    if (row[key] !== undefined && !['1', 'true'].includes(String(row[key]))) throw new Error('refused')
  }
  for (const key of ['errno', 'errorCode', 'error_code', 'errNo']) {
    if (row[key] !== undefined && !/^0+$/.test(field(row, [key]))) throw new Error('refused')
  }
  for (const key of ['code', 'resultCode']) {
    if (row[key] !== undefined && !/^(?:0+|200|201|204|ok|success)$/i.test(field(row, [key]))) throw new Error('refused')
  }
  if (row['error'] && !['false', '0'].includes(String(row['error']))) throw new Error('refused')
}

export function recordStoreTarget(row: Json, plane: boolean, key: string): void {
  const host = plane ? VOD_HOST : 'upload.qiniup.com'
  for (const name of ['host', 'endpoint']) {
    if (row[name] !== undefined && ![host, 'https://' + host, 'https://' + host + '/'].includes(field(row, [name]))) {
      throw new Error('host')
    }
  }
  if ((row['bucket'] !== undefined && row['bucket'] !== (plane ? VOD_BUCKET : QINIU_BUCKET)) ||
    (row['pathKey'] !== undefined && row['pathKey'] !== key) ||
    row['uploadUrl'] || row['redirect'] || row['callbackUrl']) throw new Error('host')
}

function storageJson(raw: string): Json {
  if (!raw || raw.length > 1024 * 1024) throw new Error('reply')
  let row: Json
  try { row = record(JSON.parse(raw) as Object) } catch { throw new Error('reply') }
  recordFlags(row)
  if (row['data'] !== undefined) recordFlags(record(row['data']))
  return row
}

function storageBytes(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
}

function storageBase64(text: string): string {
  return new util.Base64Helper().encodeToStringSync(storageBytes(text))
}

function vodEscape(text: string): string {
  return encodeURIComponent(text).replace(/[!'()*]/g, (c: string) => '%' + c.charCodeAt(0).toString(16).toUpperCase())
}

async function vodMac(secret: string, text: string): Promise<string> {
  const key = await cryptoFramework.createSymKeyGenerator('HMAC').convertKey({ data: storageBytes(secret) })
  const mac = cryptoFramework.createMac('SHA1')
  await mac.init(key)
  await mac.update({ data: storageBytes(text) })
  const raw = (await mac.doFinal()).data
  let hex = ''
  for (let i = 0; i < raw.length; i++) hex += raw[i].toString(16).padStart(2, '0')
  return hex
}

function vodTag(xml: string, tag: string): string {
  const hits = xml.match(new RegExp('<' + tag + '>[^<]*</' + tag + '>', 'g'))
  if (!hits) return ''
  if (hits.length !== 1) throw new Error('receipt')
  return hits[0].slice(tag.length + 2, -tag.length - 3)
}

function vodReceipt(raw: string, path: string, start: boolean): string {
  const root = start ? 'InitiateMultipartUploadResult' : 'CompleteMultipartUploadResult'
  const xml = raw.trim().replace(/^<\?xml[^>]*\?>\s*/i, '')
  if (!new RegExp('^<' + root + '(?: [^>]*)?>').test(xml) || !xml.endsWith('</' + root + '>') ||
    /<!|<(?:[\w.-]+:)?Error(?:\s|\/?>)/i.test(xml)) throw new Error('refused')
  const key = vodTag(xml, 'Key')
  const bucket = vodTag(xml, 'Bucket')
  if ((key && key !== path) || (bucket && bucket !== VOD_BUCKET)) throw new Error('receipt')
  return vodTag(xml, 'UploadId')
}

export class RecordStorage {
  private readonly plane: boolean
  private readonly send: ObjectSender
  private readonly key: string
  private readonly grant: string
  private readonly callback: string
  private readonly digest: string
  private readonly secret: string
  private readonly credential: Json
  private deadline: number = 0
  private maximum: number = Number.MAX_SAFE_INTEGER

  constructor(login: Login, send: ObjectSender, key: string, body: Json, token: Object) {
    this.plane = login.platform === 'feijipan'
    this.secret = login.access
    this.key = key
    this.send = send
    this.digest = field(body, ['md5'])
    if (!this.secret || login.cookie || !/^[a-f0-9]{32}$/.test(this.digest) || key.includes(this.secret) ||
      JSON.stringify(body).includes(this.secret)) throw new Error('host')
    if (this.plane) {
      if (!/^storage\/files\/\d{4}\/\d{2}\/\d{2}\/[a-zA-Z0-9_-]\/[a-zA-Z0-9_-]{1,128}\/\d{13}[a-fA-F0-9]{32}\.gz$/.test(key) ||
        body['pathKey'] !== key) throw new Error('host')
      this.credential = record(token)
      recordFlags(this.credential)
      recordStoreTarget(this.credential, true, key)
      this.grant = ''
      const access = field(this.credential, ['accessKeyId'])
      const secret = field(this.credential, ['secretAccessKey'])
      const session = field(this.credential, ['sessionToken'])
      if (!/^[A-Za-z0-9_-]{1,256}$/.test(access) || !/^[A-Za-z0-9_+=./~-]{1,1024}$/.test(secret) ||
        !/^[A-Za-z0-9_+=./~-]{1,16384}$/.test(session) ||
        [access, secret, session].some((v: string) => v.includes(this.secret))) throw new Error('host')
      if (this.credential['expiration'] !== undefined) {
        this.deadline = Math.floor(Date.parse(field(this.credential, ['expiration'])) / 1000)
        if (!Number.isSafeInteger(this.deadline) || this.deadline <= 0) throw new Error('reply')
      }
      const meta: Json = {}
      for (const name of ['fileName', 'fileType', 'userId', 'md5', 'pathKey', 'folderId', 'fileId']) meta[name] = body[name]
      meta['fileSize'] = Number(body['fileSize']) * 1024
      this.callback = storageBase64(JSON.stringify({ 'callbackMode': 'HTTP_ASYNC', 'callbackBody': JSON.stringify(meta) }))
    } else {
      if (login.platform !== 'ilanzou' || !/^disk\/\d{4}\/\d{2}\/\d{2}\/[a-zA-Z0-9_-]{1,128}\/\d{13}\.rar$/.test(key) ||
        typeof token !== 'string' || token.includes(this.secret)) throw new Error('host')
      this.grant = token
      this.callback = ''
      this.credential = {}
      // The official client builds the storage key locally. Only the fixed
      // bucket or this exact object may be covered by its signed put policy.
      const match = /^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,256}={0,2}:([A-Za-z0-9_-]{1,32768}={0,2})$/.exec(token)
      if (!match) throw new Error('host')
      let raw = ''
      try {
        const encoded = match[1].replace(/-/g, '+').replace(/_/g, '/')
        const bytes = new util.Base64Helper().decodeSync(encoded.padEnd(Math.ceil(encoded.length / 4) * 4, '='))
        raw = util.TextDecoder.create('utf-8').decodeToString(bytes)
      } catch { throw new Error('reply') }
      const policy = storageJson(raw)
      const scope = field(policy, ['scope'])
      if (raw.includes(this.secret) || (scope !== QINIU_BUCKET && scope !== QINIU_BUCKET + ':' + key) ||
        (scope !== QINIU_BUCKET || policy['insertOnly'] !== undefined) && field(policy, ['insertOnly']) !== '1' ||
        policy['returnUrl'] || policy['saveKey'] || policy['isPrefixalScope'] ||
        (policy['callbackUrl'] && !/^https:\/\/apis\.ilanzou\.com\/[a-zA-Z0-9_/-]+$/.test(field(policy, ['callbackUrl'])))) {
        throw new Error('host')
      }
      this.deadline = Number(policy['deadline'])
      if (!Number.isSafeInteger(this.deadline) || this.deadline <= 0) throw new Error('reply')
      if (policy['fsizeLimit'] !== undefined) this.maximum = Number(policy['fsizeLimit'])
      if (!Number.isSafeInteger(this.maximum) || this.maximum <= 0) throw new Error('reply')
    }
    this.fresh()
  }

  private fresh(): void {
    if (this.deadline && this.deadline <= Math.floor(Date.now() / 1000) + 10) throw new Error('grant')
  }

  private async vodHeaders(method: string, params: Fields, meta: boolean): Promise<Fields> {
    const now = Math.floor(Date.now() / 1000)
    const until = this.deadline ? Math.min(now + 600, this.deadline) : now + 600
    const time = (now - 1) + ';' + until
    const headers: Fields = { 'x-cos-security-token': field(this.credential, ['sessionToken']) }
    if (meta) headers['x-amz-meta-callback'] = this.callback
    // RCP supplies Host from the pinned URL. Sign it but never override it.
    const names = ['host'].concat(Object.keys(headers)).sort()
    const keys = Object.keys(params).sort()
    const query = keys.map((k: string) => k.toLowerCase() + '=' + vodEscape(params[k])).join('&')
    const fields = names.map((k: string) => k + '=' + vodEscape(k === 'host' ? VOD_HOST : headers[k])).join('&')
    const canonical = method.toLowerCase() + '\n/' + VOD_BUCKET + '/' + this.key + '\n' + query + '\n' + fields + '\n'
    const sha = hash.createHash('sha1')
    sha.update(storageBytes(canonical).buffer as ArrayBuffer)
    const signing = await vodMac(field(this.credential, ['secretAccessKey']), time)
    const signature = await vodMac(signing, 'sha1\n' + time + '\n' + sha.digest().toLowerCase() + '\n')
    headers['Authorization'] = 'q-sign-algorithm=sha1&q-ak=' + field(this.credential, ['accessKeyId']) +
      '&q-sign-time=' + time + '&q-key-time=' + time + '&q-header-list=' + names.join(';') +
      '&q-url-param-list=' + keys.join(';').toLowerCase() + '&q-signature=' + signature
    headers['Content-Type'] = method === 'PUT' ? 'application/octet-stream' : 'application/xml'
    return headers
  }

  private async request(file: UploadFile, state: UploadState, job: string, part: number,
    body: rcp.RequestContent | undefined, commit: boolean, tick?: (ratio: number) => void): Promise<ObjectResponse> {
    const method: rcp.HttpMethod = part || (!job && commit && this.plane) ? 'PUT' : 'POST'
    let address: string
    let headers: Fields
    this.fresh()
    if (this.plane) {
      const params: Fields = {}
      if (part) params['partNumber'] = String(part)
      if (job) params['uploadId'] = job
      else if (!commit) params['uploads'] = ''
      const query = Object.keys(params).map((k: string) => k + '=' + vodEscape(params[k])).join('&')
      address = 'https://' + VOD_HOST + '/' + VOD_BUCKET + '/' + this.key + (query ? '?' + query : '')
      headers = await this.vodHeaders(method, params, !job)
    } else {
      address = QINIU
      headers = {}
      if (job || !commit) {
        const object = storageBase64(this.key).replace(/\+/g, '-').replace(/\//g, '_')
        address += 'buckets/' + QINIU_BUCKET + '/objects/' + object + '/uploads' +
          (job ? '/' + job : '') + (part ? '/' + part : '')
        headers['Authorization'] = 'UpToken ' + this.grant
        if (body) headers['Content-Type'] = part ? 'application/octet-stream' : 'application/json'
      }
    }
    if (commit) await state.vacant(file)
    await state.checkAccount()
    await file.unchanged()
    this.fresh()
    if (commit) state.submitted = true
    const response = await this.send(method, address, headers, body, tick)
    state.check()
    await file.unchanged()
    return response
  }

  private qiniuReply(reply: ObjectResponse): Json {
    const row = storageJson(reply.raw)
    if (row['key'] !== undefined && row['key'] !== this.key) throw new Error('receipt')
    return row
  }

  private qiniuToken(reply: ObjectResponse): string {
    const token = field(this.qiniuReply(reply), ['token'])
    if (!/^[A-Za-z0-9_.:+/=-]{1,2048}$/.test(token) || token.includes(this.secret) || token === this.grant) throw new Error('receipt')
    return token
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    const size = this.plane ? Math.max(4 * 1024 * 1024, Math.ceil(file.size / 9000)) : 8 * 1024 * 1024
    if (size > MAX_PART || file.size > this.maximum || file.size > size * 10000) throw new Error('large')
    const single = file.size <= size
    let job = ''
    if (!single) {
      const init = await this.request(file, state, '', 0, undefined, false)
      job = this.plane ? vodReceipt(init.raw, this.key, true) : field(this.qiniuReply(init), ['uploadId'])
      if (!/^[A-Za-z0-9_-][A-Za-z0-9_.=-]{0,1023}$/.test(job) || job.includes(this.secret)) throw new Error('receipt')
    }
    const planeParts: string[] = []
    const qiniuParts: QiniuPart[] = []
    const digest = hash.createHash('md5')
    const inspect = (index: number, data: ArrayBuffer): void => {
      digest.update(data)
      if (index * size + data.byteLength === file.size && digest.digest().toLowerCase() !== this.digest) {
        throw new Error('changed')
      }
    }
    let token = ''
    const send = async (index: number, data: ArrayBuffer, tick: (ratio: number) => void): Promise<void> => {
      const number = index + 1
      if (single && !this.plane) {
        const form = new rcp.MultipartForm({ 'token': this.grant, 'key': this.key, 'fname': file.name,
          'file': { contentType: file.mime, remoteFileName: file.name, contentOrPath: { content: data } as rcp.FileContent } })
        const reply = await this.request(file, state, '', 0, form, true, tick)
        token = this.qiniuToken(reply)
        return
      }
      const reply = await this.request(file, state, job, single ? 0 : number, data, single, tick)
      if (this.plane) {
        if (reply.raw.trim()) throw new Error('refused')
        const tag = reply.etag
        if ((!single || tag) && !/^(?:[A-Za-z0-9._-]{1,128}|"[A-Za-z0-9._-]{1,128}")$/.test(tag)) throw new Error('checksum')
        const md5 = tag.replace(/"/g, '').toLowerCase()
        if (/^[0-9a-f]{32}$/.test(md5) && md5 !== wireMd5(data)) throw new Error('checksum')
        if (single) return
        planeParts.push('<Part><PartNumber>' + number + '</PartNumber><ETag>' + tag.replace(/"/g, '&quot;') + '</ETag></Part>')
      } else {
        const row = this.qiniuReply(reply)
        const etag = field(row, ['etag'])
        if (!/^[A-Za-z0-9_.+=/-]{1,256}$/.test(etag) || (row['md5'] !== undefined && row['md5'] !== wireMd5(data)) ||
          (row['partNumber'] !== undefined && Number(row['partNumber']) !== number) ||
          (row['uploadId'] !== undefined && row['uploadId'] !== job)) throw new Error('checksum')
        qiniuParts.push({ partNumber: number, etag })
      }
    }
    await UploadParts.send(state, file, size, send, { once: single, sequential: true, inspect })
    if (single) return this.plane ? this.key : token
    file.confirming()
    const body = this.plane ? '<CompleteMultipartUpload>' + planeParts.join('') + '</CompleteMultipartUpload>' :
      JSON.stringify({ 'fname': file.name, 'parts': qiniuParts })
    const done = await this.request(file, state, job, 0, body, true)
    if (!this.plane) return this.qiniuToken(done)
    const returned = vodReceipt(done.raw, this.key, false)
    if (returned && returned !== job) throw new Error('receipt')
    return this.key
  }
}
