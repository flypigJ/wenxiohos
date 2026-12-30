// AGPL-3.0-only. Adapted from lib/data/providers/{aliyun,pan123,c139}.dart.
// Only the logged-in drive signs API requests. A storage grant is good for
// a single uncommitted part. No commit request is ever replayed.
import { contentMd5 } from '../Files'
import { UploadFile, RapidFile, MAX_PART, SelectedBytes, validName, validParent, wireMd5 } from './UploadFile'
import { UploadParts } from './UploadParts'
import { checkUploadFlags, UploadReply, UploadSession, replyValue } from './UploadSession'
import { Pan123, panFileMatches } from '../drives/Pan123'

function uploadRecord(value: Object): UploadReply {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('reply')
  return value as UploadReply
}

function uploadFlag(row: UploadReply, key: string): boolean {
  const value = row[key]
  if (value === undefined || value === false || value === 'false' || value === 0 || value === '0') return false
  if (value === true || value === 'true' || value === 1 || value === '1') return true
  throw new Error('reply')
}

function uploadValue(row: UploadReply, key: string): string {
  const value = replyValue(row, key)
  if (!value || value.length > 4096 || /[\x00-\x1f\x7f]/.test(value)) throw new Error('reply')
  return value
}

function sameField(row: UploadReply, key: string, expected: string): void {
  if (row[key] !== undefined && replyValue(row, key) !== expected) throw new Error('receipt')
}

async function sendPart(session: UploadSession, grant: string, contentType: string,
  body: ArrayBuffer, tick: (ratio: number) => void): Promise<void> {
  const response = await session.putPart(grant, contentType, body, tick)
  const etag = response.etag.replace(/^"|"$/g, '').toLowerCase()
  if (/^[0-9a-f]{32}$/.test(etag) && etag !== wireMd5(body)) throw new Error('checksum')
}

function aliReceipt(row: UploadReply, parent: string, file: UploadFile, id: string): void {
  checkUploadFlags(row)
  const location = parent.split(':')
  sameField(row, 'drive_id', location[0])
  sameField(row, 'parent_file_id', location[1])
  sameField(row, 'file_id', id)
  sameField(row, 'name', file.name)
  sameField(row, 'size', String(file.size))
  sameField(row, 'type', 'file')
}

export async function uploadAliyun(session: UploadSession, file: UploadFile): Promise<string> {
  const drive = session.ali
  if (!drive || session.platform !== 'aliyun') throw new Error('unsupported')
  const length = Math.max(10 * 1024 * 1024, Math.ceil(file.size / 9000))
  if (length > MAX_PART) throw new Error('large')
  const count = Math.ceil(file.size / length)
  await session.checkAccount()
  session.submitted = true
  const start = await drive.beginUpload(session.parent, file.name, file.size, count)
  session.check()
  if (uploadFlag(start, 'exist')) {
    session.submitted = false
    throw new Error('duplicate')
  }
  const id = uploadValue(start, 'file_id')
  if (!/^[A-Za-z0-9_-]{1,160}$/.test(id) || id === 'root') throw new Error('reply')
  const remote = session.parent.split(':')[0] + ':' + id
  aliReceipt(start, session.parent, file, id)
  if (uploadFlag(start, 'rapid_upload')) return remote
  const upload = uploadValue(start, 'upload_id')
  const raw = start['part_info_list']
  if (!Array.isArray(raw) || raw.length !== count) throw new Error('reply')
  const grants = new Map<number, UploadReply>()
  const urls = new Set<string>()
  for (const entry of raw as Object[]) {
    const part = uploadRecord(entry)
    const index = Number(replyValue(part, 'part_number'))
    const url = replyValue(part, 'upload_url')
    if (!Number.isSafeInteger(index) || index < 1 || index > count || grants.has(index) || urls.has(url)) {
      throw new Error('reply')
    }
    session.checkPart(url, index, upload)
    grants.set(index, part)
    urls.add(url)
  }
  session.submitted = false
  await UploadParts.send(session, file, length, async (i: number, body: ArrayBuffer, tick: (ratio: number) => void) => {
    const part = grants.get(i + 1)
    if (!part) throw new Error('reply')
    await sendPart(session, replyValue(part, 'upload_url'), replyValue(part, 'content_type'), body, tick)
  })
  await session.vacant(file)
  await session.checkAccount()
  file.confirming()
  session.submitted = true
  const saved = await drive.completeUpload(session.parent, id, upload)
  session.check()
  aliReceipt(saved, session.parent, file, id)
  if (saved['status'] && saved['status'] !== 'available') throw new Error('pending')
  return remote
}

function panReceipt(info: UploadReply, parent: string, file: UploadFile, md5: string, expected: string): string {
  checkUploadFlags(info)
  const id = replyValue(info, 'FileId') || expected
  if (!/^[1-9]\d{0,31}$/.test(id) || id !== expected) throw new Error('receipt')
  sameField(info, 'ParentFileId', parent)
  sameField(info, 'FileName', file.name)
  sameField(info, 'Size', String(file.size))
  sameField(info, 'Type', '0')
  const digest = replyValue(info, 'Etag')
  if (digest && digest.toLowerCase() !== md5) throw new Error('receipt')
  return id
}

// The 123 upload initializer can acknowledge an allocation even on a miss.
// Never exchange its grant for storage URLs or submit a completion request.
export async function rapidPan123(session: UploadSession, source: RapidFile): Promise<string | undefined> {
  const drive = session.pan
  if (!drive || session.platform !== 'pan123') throw new Error('unsupported')
  const md5 = contentMd5(source.md5)
  const file: RapidFile = { name: source.name, size: source.size, md5: md5 }
  if (!md5 || !validName(file.name) || !validParent('pan123', session.parent) ||
    !Number.isSafeInteger(file.size) || file.size <= 0) throw new Error('range')
  if (session.submitted) throw new Error('pending')
  await session.checkAccount()
  if (session.submitted) throw new Error('pending')
  session.submitted = true
  const start = await drive.beginUpload(session.parent, file.name, file.size, md5)
  session.check()
  if (start['Reuse'] === undefined) throw new Error('receipt')
  const reuse = uploadFlag(start, 'Reuse')
  const info: UploadReply = start['Info'] === undefined ? {} : uploadRecord(start['Info'])
  const id = replyValue(info, 'FileId') || replyValue(start, 'FileId')
  for (const row of [start, info]) {
    checkUploadFlags(row)
    sameField(row, 'FileName', file.name)
    if (!panFileMatches(row, session.parent, id, file.size, md5) ||
      (row['Reuse'] !== undefined && uploadFlag(row, 'Reuse') !== reuse) ||
      (row['reuse'] !== undefined && uploadFlag(row, 'reuse') !== reuse) ||
      /^(failed|error|canceled|cancelled|rejected|denied)$/i.test(replyValue(row, 'status'))) throw new Error('receipt')
  }
  if (!reuse) {
    session.submitted = false
    return undefined
  }
  if (!id) throw new Error('receipt')
  return id
}

async function panResult(session: UploadSession, drive: Pan123, body: UploadReply): Promise<UploadReply> {
  let reply: UploadReply = {}
  try {
    reply = await drive.uploadStep('complete', body)
  } catch (error) {
    session.check()
    const reason = (error as Error).message
    if (/拒绝|权限|账号|过期|已关闭|重新登录|限流|频繁/.test(reason)) throw new Error(reason)
    // If the response was lost, only ask for this exact job's existing receipt.
  }
  const deadline = Date.now() + 15 * 60 * 1000
  for (let attempt = 0; attempt <= 450; attempt++) {
    session.check()
    checkUploadFlags(reply)
    if (reply['file_info']) {
      const info = uploadRecord(reply['file_info'])
      if (replyValue(info, 'FileId') && replyValue(info, 'FileId') !== '0') return info
    }
    if (attempt === 450 || Date.now() >= deadline) break
    if (attempt) {
      const seconds = Math.max(1, Math.min(10, Number(replyValue(reply, 'duration')) || 2))
      await new Promise<void>((resolve) => setTimeout(resolve, seconds * 1000))
    }
    await session.checkAccount()
    reply = await drive.uploadStep('result', body)
  }
  throw new Error('pending')
}

export async function uploadPan123(session: UploadSession, file: UploadFile, md5: string): Promise<string> {
  const drive = session.pan
  if (!drive || session.platform !== 'pan123') throw new Error('unsupported')
  await session.checkAccount()
  session.submitted = true
  const start = await drive.beginUpload(session.parent, file.name, file.size, md5)
  session.check()
  checkUploadFlags(start)
  const info: UploadReply = start['Info'] ? uploadRecord(start['Info']) : {}
  const reuse = uploadFlag(start, 'Reuse')
  const id = reuse ? replyValue(info, 'FileId') || replyValue(start, 'FileId') :
    replyValue(start, 'FileId') || replyValue(info, 'FileId')
  panReceipt(info, session.parent, file, md5, id)
  if (reuse) return id
  const upload = uploadValue(start, 'UploadId')
  const bucket = uploadValue(start, 'Bucket')
  const key = uploadValue(start, 'Key')
  const node = uploadValue(start, 'StorageNode')
  session.submitted = false
  // Only the provider-issued, per-part signed URL flow is supported.
  // Do not import a general S3 credential or forward a session token.
  if (start['AccessKeyId'] || start['SecretAccessKey'] || start['SessionToken']) throw new Error('unsupported')
  const count = Math.ceil(file.size / MAX_PART)
  const used = new Map<string, number>()
  const targets = new Map<number, string>()
  const authorize = async (n: number): Promise<string> => {
    await session.checkAccount()
    const result = await drive.uploadStep(count === 1 ? 'single' : 'part', {
      'StorageNode': node, 'bucket': bucket, 'key': key, 'uploadId': upload,
      'partNumberStart': n, 'partNumberEnd': n + 1
    })
    session.check()
    checkUploadFlags(result)
    const grants = uploadRecord(result['presignedUrls'])
    const grant = replyValue(grants, String(n))
    if (used.has(grant) && used.get(grant) !== n) throw new Error('reply')
    session.checkPart(grant, n, upload)
    const target = grant.split('?')[0]
    if (targets.has(n) && targets.get(n) !== target) throw new Error('host')
    targets.set(n, target)
    used.set(grant, n)
    return grant
  }
  // The drive has a single control client. Only the independent object PUTs
  // overlap. A failed grant also stops all pending authorizations.
  let signing = Promise.resolve()
  const send = async (i: number, body: ArrayBuffer, tick: (ratio: number) => void): Promise<void> => {
    const grant = signing.then(() => authorize(i + 1))
    signing = grant.then(() => {})
    await signing
    await sendPart(session, await grant, file.mime, body, tick)
    targets.delete(i + 1)
  }
  await UploadParts.send(session, file, MAX_PART, send, { once: count === 1 })
  await session.vacant(file)
  await session.checkAccount()
  file.confirming()
  session.submitted = true
  const receipt = await panResult(session, drive, { 'StorageNode': node, 'bucket': bucket,
    'key': key, 'uploadId': upload, 'fileId': id, 'fileSize': file.size, 'isMultipart': count > 1 })
  return panReceipt(receipt, session.parent, file, md5, id)
}

function mobileParts(file: UploadFile, size: number, first: number, count: number): UploadReply[] {
  const parts: UploadReply[] = []
  for (let index = first; index < Math.min(count, first + 100); index++) {
    const position: UploadReply = { 'partOffset': index * size }
    parts.push({ 'partNumber': index + 1, 'partSize': Math.min(size, file.size - index * size),
      'parallelHashCtx': position })
  }
  return parts
}

function mobileReceipt(row: UploadReply, file: UploadFile, id: string, parent: string, hash: string): void {
  checkUploadFlags(row)
  sameField(row, 'fileId', id)
  sameField(row, 'parentFileId', parent === '0' ? 'root' : parent)
  sameField(row, 'type', 'file')
  sameField(row, 'name', file.name)
  sameField(row, 'size', String(file.size))
  if (row['contentHash'] && replyValue(row, 'contentHash').toLowerCase() !== hash) throw new Error('receipt')
}

export async function uploadMobile(session: UploadSession, file: UploadFile): Promise<string> {
  const drive = session.mobile
  if (!drive || session.platform !== 'c139') throw new Error('unsupported')
  const size = (file.size > 30 * 1024 * 1024 * 1024 ? 512 : 100) * 1024 * 1024
  const count = Math.ceil(file.size / size)
  const hash = await file.sha256()
  await session.vacant(file)
  await session.checkAccount()
  session.submitted = true
  const start = await drive.beginUpload(session.parent, file.name, file.size, hash, mobileParts(file, size, 0, count))
  session.check()
  if (uploadFlag(start, 'exist')) {
    session.submitted = false
    throw new Error('duplicate')
  }
  const id = uploadValue(start, 'fileId')
  if (!/^[A-Za-z0-9_-]{1,256}$/.test(id) || ['0', 'root'].includes(id)) throw new Error('reply')
  mobileReceipt(start, file, id, session.parent, hash)
  if (uploadFlag(start, 'rapidUpload')) return id
  const upload = uploadValue(start, 'uploadId')
  session.submitted = false
  const used = new Set<string>()
  file.uploading(0)
  for (let first = 0; first < count; first += 100) {
    await session.checkAccount()
    const batch = first ? await drive.nextUpload(session.parent, id, upload, mobileParts(file, size, first, count)) : start
    checkUploadFlags(batch)
    sameField(batch, 'fileId', id)
    sameField(batch, 'uploadId', upload)
    const raw = batch['partInfos']
    const expected = Math.min(100, count - first)
    if (!Array.isArray(raw) || raw.length !== expected) throw new Error('reply')
    const grants = new Map<number, string>()
    for (const entry of raw as Object[]) {
      const part = uploadRecord(entry)
      const index = Number(replyValue(part, 'partNumber'))
      const url = replyValue(part, 'uploadUrl')
      if (!Number.isSafeInteger(index) || index <= first || index > first + expected || grants.has(index) ||
        used.has(url)) throw new Error('reply')
      session.checkPart(url, index, upload)
      grants.set(index, url)
      used.add(url)
    }
    for (let i = first; i < first + expected; i++) {
      const address = grants.get(i + 1)
      if (!address) throw new Error('reply')
      const offset = i * size
      const bytes = Math.min(size, file.size - offset)
      await UploadParts.once(session, async (): Promise<void> => {
        const source = new SelectedBytes(file, offset, bytes)
        await session.putMobile(address, bytes, (limit: number) => source.read(limit),
          (ratio: number) => file.uploading(offset + Math.floor((bytes - 1) * ratio)))
        await source.complete()
      })
      file.uploading(offset + bytes)
    }
  }
  await session.vacant(file)
  await session.checkAccount()
  file.confirming()
  session.submitted = true
  const saved = await drive.completeUpload(session.parent, id, upload, hash)
  session.check()
  mobileReceipt(saved, file, id, session.parent, hash)
  return id
}
