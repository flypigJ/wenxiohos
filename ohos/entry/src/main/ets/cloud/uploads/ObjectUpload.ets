// AGPL-3.0-only. Adapted from lib/data/uploads/{upload_io,s3_upload}.dart.
// A provider-issued session grant is confined to one object. Do not put a
// permanent key, account bearer, cookie or verifier on a storage request.
import { rcp } from '@kit.RemoteCommunicationKit'
import { hash } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { Json, Fields, Login, field, record } from '../drives/Protocol'
import { UploadFile, MAX_PART, wireMd5 } from './UploadFile'

export interface ObjectResponse {
  raw: string
  etag: string
  date: string
}
export type ObjectSender = (method: rcp.HttpMethod, address: string, headers: Fields,
  body: rcp.RequestContent | undefined, progress?: (ratio: number) => void) => Promise<ObjectResponse>

export interface UploadState {
  submitted: boolean
  reservation?: string
  check(): void
  checkAccount(): Promise<void>
  vacantName(name: string): Promise<void>
  vacant(file: UploadFile, reserved?: string): Promise<void>
}

function objectBytes(value: string): Uint8Array {
  return new util.TextEncoder().encodeInto(value)
}

function objectSHA256(body: ArrayBuffer | string): string {
  const digest = hash.createHash('sha256')
  digest.update(typeof body === 'string' ? objectBytes(body).buffer as ArrayBuffer : body)
  return digest.digest().toLowerCase()
}

async function objectMac(algorithm: string, key: Uint8Array, message: string): Promise<Uint8Array> {
  const secret = await cryptoFramework.createSymKeyGenerator('HMAC').convertKey({ data: key })
  const mac = cryptoFramework.createMac(algorithm)
  await mac.init(secret)
  await mac.update({ data: objectBytes(message) })
  return (await mac.doFinal()).data
}

function objectEscape(value: string): string {
  return encodeURIComponent(value).replace(/[!'()*]/g, (c: string) =>
    '%' + c.charCodeAt(0).toString(16).toUpperCase())
}

function nodeHost(platform: string, bucket: string, endpoint: string): string {
  const match = /^(?:https:\/\/)?([a-z0-9.-]{1,246})(?::443)?\/?$/.exec(endpoint)
  if (!match || !/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket)) throw new Error('host')
  const host = match[1]
  if (!host.split('.').every((s: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(s)) ||
    /^(?:api|api-drive|api-pan|account|user|passport|www|login|share)\./.test(host)) throw new Error('host')
  const resolved = platform === 'pikpak' || host.startsWith(bucket + '.') ? host : bucket + '.' + host
  if (resolved.length > 253) throw new Error('host')
  if (platform === 'xunlei' && resolved.endsWith('.xunlei.com')) return resolved
  if (platform === 'pikpak' && /\.mypikpak\.(?:com|net)$/.test(resolved)) return resolved
  if (platform === 'guangya' && resolved.endsWith('.guangyapan.com')) return resolved
  if ((platform === 'guangya' || platform === 'pikpak') && resolved.startsWith(bucket + '.') &&
    /^[a-z0-9-]+\.oss-[a-z0-9-]+\.aliyuncs\.com$/.test(resolved)) return resolved
  throw new Error('host')
}

function xmlField(xml: string, name: string): string {
  const values = xml.match(new RegExp('<' + name + '>([^<]*)</' + name + '>', 'g'))
  if (!values) return ''
  if (values.length !== 1) throw new Error('receipt')
  return values[0].slice(name.length + 2, -name.length - 3)
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&apos;/g, "'").replace(/&quot;/g, '"').replace(/&amp;/g, '&')
}

function grantValue(grant: Json, credentials: Json, key: string): string {
  const direct = field(grant, [key])
  const nested = field(credentials, [key])
  if (direct && nested && direct !== nested) throw new Error('receipt')
  return direct || nested
}

export class ObjectUpload {
  private readonly platform: string
  private readonly bucket: string
  private readonly host: string
  private readonly path: string
  private readonly key: string
  private readonly access: string
  private readonly secret: string
  private readonly token: string
  private readonly send: ObjectSender

  constructor(login: Login, grant: Json, send: ObjectSender) {
    const g = login.platform === 'guangya'
    const creds = g && grant['creds'] ? record(grant['creds']) : grant
    this.platform = login.platform
    this.bucket = field(grant, [g ? 'bucketName' : 'bucket'])
    this.key = field(grant, [g ? 'objectPath' : 'key'])
    this.access = grantValue(grant, creds, g ? 'accessKeyID' : 'access_key_id')
    this.secret = grantValue(grant, creds, g ? 'secretAccessKey' : 'access_key_secret')
    this.token = grantValue(grant, creds, g ? 'sessionToken' : 'security_token')
    const endpoint = field(grant, g ? ['fullEndPoint', 'endPoint'] : ['endpoint'])
    this.host = nodeHost(login.platform, this.bucket, endpoint)
    if (!/^[A-Za-z0-9_.-]{4,256}$/.test(this.access) || !/^[\x21-\x7e]{8,4096}$/.test(this.secret) ||
      !/^[\x21-\x7e]{8,16384}$/.test(this.token) || !this.key || this.key.length > 2048 ||
      /[\\%?#\x00-\x1f\x7f]/.test(this.key)) throw new Error('host')
    for (const value of [this.key, this.host, this.access, this.secret, this.token]) {
      if (value.includes(login.access) || (login.verification && value.includes(login.verification))) throw new Error('host')
    }
    const segments = this.key.split('/')
    if (segments.some((segment: string) => !segment || segment === '.' || segment === '..')) throw new Error('host')
    this.path = '/' + segments.map((segment: string) => objectEscape(segment)).join('/')
    this.send = send
  }

  private async s3(method: string, query: string, body: string | ArrayBuffer): Promise<Fields> {
    const digest = objectSHA256(body)
    const stamp = new Date().toISOString().slice(0, 19).replace(/[:-]/g, '') + 'Z'
    const date = stamp.slice(0, 8)
    const fields = 'host:' + this.host + '\nx-amz-content-sha256:' + digest + '\nx-amz-date:' + stamp +
      '\nx-amz-security-token:' + this.token + '\n'
    const names = 'host;x-amz-content-sha256;x-amz-date;x-amz-security-token'
    const canonical = [method, this.path, query, fields, names, digest].join('\n')
    const scope = date + '/xunlei/s3/aws4_request'
    let material = objectBytes('AWS4' + this.secret)
    for (const step of [date, 'xunlei', 's3', 'aws4_request']) {
      material = await objectMac('SHA256', material, step)
    }
    const signed = ['AWS4-HMAC-SHA256', stamp, scope, objectSHA256(canonical)].join('\n')
    const signature = await objectMac('SHA256', material, signed)
    let text = ''
    for (const n of signature) text += n.toString(16).padStart(2, '0')
    return { 'x-amz-content-sha256': digest, 'x-amz-date': stamp, 'x-amz-security-token': this.token,
      'Authorization': 'AWS4-HMAC-SHA256 Credential=' + this.access + '/' + scope +
        ', SignedHeaders=' + names + ', Signature=' + text }
  }

  private async oss(method: string, query: string, type: string): Promise<Fields> {
    const date = new Date().toUTCString()
    const resource = '/' + this.bucket + '/' + this.key + (query ? '?' + query : '')
    const canonical = [method, '', type, date, 'x-oss-security-token:' + this.token, resource].join('\n')
    const signature = await objectMac('SHA1', objectBytes(this.secret), canonical)
    return { 'Date': date, 'x-oss-security-token': this.token,
      'Authorization': 'OSS ' + this.access + ':' + new util.Base64Helper().encodeToStringSync(signature) }
  }

  private async request(file: UploadFile, body: string | ArrayBuffer, job: string = '', part: number = 0,
    progress?: (ratio: number) => void): Promise<ObjectResponse> {
    const put = typeof body !== 'string'
    const method: rcp.HttpMethod = put ? 'PUT' : 'POST'
    const type = this.platform === 'pikpak' ? 'application/octet-stream' : put ? file.mime : 'application/xml'
    const prefix = part > 0 ? 'partNumber=' + part + '&' : ''
    const query = job ? prefix + 'uploadId=' + objectEscape(job) : put ? '' : 'uploads='
    const resource = job ? prefix + 'uploadId=' + job : put ? '' : 'uploads'
    const headers = this.platform === 'xunlei' ? await this.s3(method, query, body) : await this.oss(method, resource, type)
    headers['Content-Type'] = type
    const url = 'https://' + this.host + this.path + (query ? '?' + query : '')
    const result = await this.send(method, url, headers, body, progress)
    if (put) {
      if (result.raw.trim()) throw new Error('refused')
      return result
    }
    const tag = job ? 'CompleteMultipartUploadResult' : 'InitiateMultipartUploadResult'
    const xml = result.raw.trim().replace(/^<\?xml[^>]*\?>\s*/i, '')
    if (!new RegExp('^<' + tag + '(?: [^>]*)?>').test(xml) || !xml.endsWith('</' + tag + '>') ||
      /<(?:[\w.-]+:)?Error(?:\s|\/?>)/i.test(xml)) throw new Error('refused')
    const bucket = xmlField(xml, 'Bucket')
    const key = xmlField(xml, 'Key')
    if ((bucket && bucket !== this.bucket) || (key && key !== this.key)) throw new Error('receipt')
    return result
  }

  async upload(file: UploadFile, state: UploadState, reserved: string): Promise<void> {
    const size = Math.max(8 * 1024 * 1024, Math.ceil(file.size / 9000))
    if (size > MAX_PART) throw new Error('large')
    const single = this.platform === 'xunlei' && file.size <= size
    let job = ''
    if (!single) {
      const init = await this.request(file, '')
      job = xmlField(init.raw, 'UploadId')
      if (!/^[A-Za-z0-9_+./=~-]{1,2048}$/.test(job)) throw new Error('reply')
    }
    state.submitted = false
    file.uploading(0)
    const parts: string[] = []
    for (let offset = 0; offset < file.size; offset += size) {
      const data = await file.readPart(offset, Math.min(size, file.size - offset))
      if (single) {
        await state.vacant(file, reserved)
        state.submitted = true
      }
      const n = parts.length + 1
      const response = await this.request(file, data, job, single ? 0 : n,
        (ratio: number) => file.uploading(offset + Math.floor((data.byteLength - 1) * ratio)))
      const tag = response.etag
      if ((!single || tag) && !/^(?:[a-z0-9._-]{1,128}|"[a-z0-9._-]{1,128}")$/i.test(tag)) throw new Error('checksum')
      const digest = tag.replace(/"/g, '').toLowerCase()
      if (/^[0-9a-f]{32}$/.test(digest) && digest !== wireMd5(data)) throw new Error('checksum')
      parts.push('<Part><PartNumber>' + n + '</PartNumber><ETag>' + tag.replace(/"/g, '&quot;') + '</ETag></Part>')
      file.uploading(offset + data.byteLength)
    }
    if (single) return
    await state.vacant(file, reserved)
    await state.checkAccount()
    file.confirming()
    state.submitted = true
    await this.request(file, '<CompleteMultipartUpload>' + parts.join('') + '</CompleteMultipartUpload>', job)
  }
}
