// AGPL-3.0-only. Adapted from lib/data/providers/uploads/quark_upload.dart.
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { FileHashes, MAX_PART, UploadFile, wireMd5 } from './UploadFile'
import { ossOrigin, parseReply, replyValue, UploadFields, UploadReply, UploadSession } from './UploadSession'

const OSS_AGENT = 'aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit'

function xmlDigest(xml: string): string {
  const hex = wireMd5(new util.TextEncoder().encodeInto(xml).buffer as ArrayBuffer)
  const raw = new Uint8Array(16)
  for (let i = 0; i < raw.length; i++) raw[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16)
  return new util.Base64Helper().encodeToStringSync(raw)
}

function keyPath(key: string): string {
  if (!key || key.length > 2048 || /[\s?#\\\x00-\x1f\x7f%]/.test(key)) throw new Error('host')
  const parts = key.split('/')
  if (parts.some((s: string) => !s || s === '.' || s === '..')) throw new Error('host')
  return parts.map((s: string) => encodeURIComponent(s)).join('/')
}

function receipt(data: UploadReply, session: UploadSession, file: UploadFile): string {
  if ((data['file_name'] !== undefined && data['file_name'] !== file.name) ||
    (data['pdir_fid'] !== undefined && replyValue(data, 'pdir_fid') !== session.parent) ||
    (data['size'] !== undefined && replyValue(data, 'size') !== String(file.size))) throw new Error('receipt')
  return replyValue(data, 'fid')
}

export class QuarkUpload {
  private session: UploadSession
  private origin: string
  private ua: string
  private query: string
  private partSize: number = 8 * 1024 * 1024
  private clockOffset: number = 0

  constructor(session: UploadSession) {
    this.session = session
    const quark = session.platform === 'quark'
    this.origin = quark ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    this.query = quark ? '?pr=ucpro&fr=pc' : '?pr=UCBrowser&fr=pc'
    this.ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      (quark ? 'Chrome/130.0.0.0 Safari/537.36 quark-cloud-drive/2.5.20' : 'Chrome/120.0.0.0 Safari/537.36')
  }

  private async post(path: string, body: UploadReply): Promise<UploadReply> {
    const response = await this.session.send('POST', this.session.api + path + this.query, {
      'Origin': this.origin, 'Referer': this.origin + '/', 'User-Agent': this.ua,
      'Content-Type': 'application/json;charset=UTF-8'
    }, JSON.stringify(body))
    const reply = parseReply(response.raw)
    const code = replyValue(reply, 'code')
    const status = replyValue(reply, 'status')
    if (code === '401' || status === '401') throw new Error('login')
    if (code === '32003') throw new Error('quota')
    if ((status && status !== '200') || (code && code !== '0') || (!status && !code)) throw new Error('refused')
    const server = Date.parse(response.date)
    if (Number.isFinite(server)) this.clockOffset = server - Date.now()
    if (path === 'file/upload/pre') {
      const meta = reply['metadata'] as UploadReply
      if (meta && meta['part_size'] !== undefined) this.partSize = Number(meta['part_size'])
    }
    const data = reply['data'] as UploadReply
    if (!data && path === 'file/upload/finish') return {}
    if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error('reply')
    return data
  }

  private async authorize(pre: UploadReply, meta: string): Promise<string> {
    const data = await this.post('file/upload/auth', {
      'task_id': pre['task_id'], 'auth_info': pre['auth_info'], 'auth_meta': meta
    })
    const key = replyValue(data, 'auth_key')
    if (!key || key.length > 8192 || /[\x00-\x1f\x7f]/.test(key)) throw new Error('reply')
    return key
  }

  private date(): string {
    return new Date(Date.now() + this.clockOffset).toUTCString()
  }

  async upload(file: UploadFile, sums: FileHashes): Promise<string> {
    const pre = await this.post('file/upload/pre', {
      'ccp_hash_update': true, 'dir_name': '', 'file_name': file.name, 'format_type': file.mime,
      'pdir_fid': this.session.parent, 'size': file.size, 'l_created_at': file.modified, 'l_updated_at': file.modified,
      'same_path_reuse': false
    })
    const task = replyValue(pre, 'task_id')
    if (!task || task.length > 2048) throw new Error('reply')
    receipt(pre, this.session, file)
    this.session.submitted = true
    const hashed = await this.post('file/update/hash', { 'task_id': task, 'md5': sums.md5, 'sha1': sums.sha1 })
    if (hashed['finish'] === true || replyValue(hashed, 'finish') === '1') return receipt(hashed, this.session, file)
    this.session.submitted = false
    const bucket = replyValue(pre, 'bucket')
    const object = replyValue(pre, 'obj_key')
    const upload = replyValue(pre, 'upload_id')
    const endpoint = ossOrigin(replyValue(pre, 'upload_url'), bucket)
    if (!endpoint || !/^[A-Za-z0-9+_=.\/-]{1,2048}$/.test(upload)) throw new Error('host')
    this.session.bindStorage(endpoint)
    const url = endpoint + '/' + keyPath(object)
    const mime = replyValue(pre, 'format_type').trim() || file.mime
    if (!/^[a-z0-9.+-]+\/[a-z0-9.+_-]+$/i.test(mime) || !pre['auth_info'] ||
      !pre['callback'] || typeof pre['callback'] !== 'object' || Array.isArray(pre['callback'])) throw new Error('reply')
    if (!Number.isSafeInteger(this.partSize) || this.partSize < 1 || this.partSize > MAX_PART ||
      Math.ceil(file.size / this.partSize) > 10000) throw new Error('range')
    const parts: string[] = []
    const second = hash.createHash('md5')
    file.uploading(0)
    for (let start = 0; start < file.size; start += this.partSize) {
      const n = parts.length + 1
      const data = await file.readPart(start, Math.min(this.partSize, file.size - start))
      second.update(data)
      const date = this.date()
      const auth = await this.authorize(pre, 'PUT\n\n' + mime + '\n' + date + '\nx-oss-date:' + date +
        '\nx-oss-user-agent:' + OSS_AGENT + '\n/' + bucket + '/' + object + '?partNumber=' + n + '&uploadId=' + upload)
      const head: UploadFields = { 'Authorization': auth, 'Content-Type': mime, 'Referer': this.origin + '/',
        'x-oss-date': date, 'x-oss-user-agent': OSS_AGENT }
      const target = url + '?partNumber=' + n + '&uploadId=' + encodeURIComponent(upload)
      const result = await this.session.send('PUT', target, head, data,
        (ratio: number) => file.uploading(start + Math.floor((data.byteLength - 1) * ratio)))
      if (/<(?:[\w-]+:)?Error(?:\s|>)/i.test(result.raw)) throw new Error('refused')
      const etag = result.etag
      if (!/^(?:[a-z0-9._-]{1,128}|"[a-z0-9._-]{1,128}")$/i.test(etag)) throw new Error('checksum')
      const digest = etag.replace(/"/g, '').toLowerCase()
      if (/^[a-f0-9]{32}$/.test(digest) && digest !== wireMd5(data)) throw new Error('checksum')
      parts.push('<Part><PartNumber>' + n + '</PartNumber><ETag>' + etag.replace(/"/g, '&quot;') + '</ETag></Part>')
      file.uploading(start + data.byteLength)
    }
    if (second.digest().toLowerCase() !== sums.md5) throw new Error('changed')
    await this.session.vacant(file)
    file.confirming()
    const xml = '<CompleteMultipartUpload>' + parts.join('') + '</CompleteMultipartUpload>'
    const md5 = xmlDigest(xml)
    const date = this.date()
    const callback = new util.Base64Helper().encodeToStringSync(
      new util.TextEncoder().encodeInto(JSON.stringify(pre['callback'])))
    if (callback.length > 65536) throw new Error('reply')
    const key = await this.authorize(pre, 'POST\n' + md5 + '\napplication/xml\n' + date + '\nx-oss-callback:' +
      callback + '\nx-oss-date:' + date + '\nx-oss-user-agent:' + OSS_AGENT + '\n/' + bucket + '/' + object +
      '?uploadId=' + upload)
    this.session.submitted = true
    const merged = await this.session.send('POST', url + '?uploadId=' + encodeURIComponent(upload), {
      'Authorization': key, 'Content-Type': 'application/xml', 'Content-MD5': md5, 'Referer': this.origin + '/',
      'x-oss-callback': callback, 'x-oss-date': date, 'x-oss-user-agent': OSS_AGENT
    }, xml)
    if (/<(?:[\w-]+:)?Error(?:\s|>)/i.test(merged.raw)) throw new Error('refused')
    const result = await this.post('file/upload/finish', { 'obj_key': object, 'task_id': task })
    return receipt(result, this.session, file)
  }
}
