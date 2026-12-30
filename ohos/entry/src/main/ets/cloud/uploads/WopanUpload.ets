// AGPL-3.0-only. Personal-space upload2C from lib/data/providers/wopan.dart.
import { rcp } from '@kit.RemoteCommunicationKit'
import { DriveFile } from '../Files'
import { field, Json, Login, record } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { Wopan } from '../drives/Wopan'
import { woEnvelope } from '../ShareCodec'
import { ObjectSender, UploadState } from './ObjectUpload'
import { UploadParts } from './UploadParts'
import { UploadFile, validName } from './UploadFile'

const FALLBACK = 'https://tjupload.pan.wo.cn'
const UPLOAD = '/openapi/client/upload2C'
const PART = 8 * 1024 * 1024
const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36'

function woReceipt(raw: string, parent: string, name: string, size: number, index: number, count: number): string {
  let result: Json
  try {
    result = record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object)
  } catch { throw new Error('reply') }
  let fid = ''
  if (!result || result['code'] !== '0000') throw new Error('refused')
  const rows: Json[] = [result]
  if (result['data'] !== undefined && result['data'] !== null) {
    if (typeof result['data'] !== 'object' || Array.isArray(result['data'])) throw new Error('reply')
    rows.push(record(result['data']))
  }
  for (const row of rows) {
    if ((row['code'] !== undefined && row['code'] !== '0000') || row['error'] ||
      (row['success'] !== undefined && !['1', 'true'].includes(String(row['success']))) ||
      (row['errorCode'] !== undefined && !/^0+$/.test(String(row['errorCode']))) ||
      (row['status'] !== undefined && !['0000', '200', '0', 'ok', 'success'].includes(String(row['status']).toLowerCase()))) {
      throw new Error('refused')
    }
    if (row['fid'] !== undefined) {
      const value = field(row, ['fid'])
      if (!value || value === '0' || value.length > 512 || /[\x00-\x20\x7f]/.test(value) ||
        (fid && value !== fid)) throw new Error('receipt')
      fid = value
    }
    if ((row['directoryId'] !== undefined && field(row, ['directoryId']) !== parent) ||
      (row['fileName'] !== undefined && row['fileName'] !== name) ||
      (row['fileSize'] !== undefined && field(row, ['fileSize']) !== String(size)) ||
      (row['partIndex'] !== undefined && field(row, ['partIndex']) !== String(index)) ||
      (row['totalPart'] !== undefined && field(row, ['totalPart']) !== String(count))) throw new Error('receipt')
  }
  return fid
}

function batchNumber(now: Date): string {
  return String(now.getFullYear()) + [now.getMonth() + 1, now.getDate(), now.getHours(), now.getMinutes(),
    now.getSeconds()].map((n: number) => String(n).padStart(2, '0')).join('')
}

export class WopanUpload {
  readonly reader: Wopan
  private readonly parent: string
  private readonly send: ObjectSender
  private readonly access: string
  private expectedFid: string = ''

  constructor(login: Login, parent: string, send: ObjectSender) {
    if (login.platform !== 'wopan' || !login.access || /[\x00-\x20\x7f]/.test(login.access)) throw new Error('login')
    if (!/^[a-zA-Z0-9_-]{1,128}$/.test(parent)) throw new Error('space')
    this.access = login.access
    this.parent = parent
    this.send = send
    this.reader = new Wopan(login, new DriveTransport(login))
  }

  verifyReceipt(entry: DriveFile): void {
    if (this.expectedFid && !this.reader.matchesUpload(entry, this.parent, this.expectedFid)) throw new Error('receipt')
    this.expectedFid = ''
  }

  async folder(name: string): Promise<string> {
    if (!validName(name)) throw new Error('name')
    return this.reader.uploadFolder(this.parent, name)
  }

  private async zone(state: UploadState): Promise<string> {
    const host = (await this.reader.uploadZone(this.parent)).replace(/\/$/, '')
    await state.checkAccount()
    if (!host || host === FALLBACK || host === 'https://gxupload.pan.wo.cn') return FALLBACK + UPLOAD
    if (!/^https:\/\/[a-z0-9][a-z0-9-]{0,39}upload\.(?:pan|mail)\.wo\.cn$/.test(host)) throw new Error('host')
    // Zone discovery may advertise a retired region. Probe without a body
    // or session. Never resend file bytes to another zone after a POST.
    try {
      await this.send('HEAD', host + UPLOAD, { 'User-Agent': UA }, undefined)
      return host + UPLOAD
    } catch (err) {
      state.check()
      if ((err as Error).message !== 'network') throw err as Error
      return FALLBACK + UPLOAD
    }
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    if (!validName(file.name)) throw new Error('name')
    if (!Number.isSafeInteger(file.size) || file.size < 1 || file.size > PART * 20000) throw new Error('large')
    await state.checkAccount()
    const url = await this.zone(state)
    await state.checkAccount()
    const type = await this.reader.uploadType(file.name)
    const now = new Date()
    const unique = String(now.getTime())
    const info: Json = { 'spaceType': '0', 'directoryId': this.parent, 'batchNo': batchNumber(now),
      'fileName': file.name, 'fileSize': file.size, 'fileType': type }
    const encoded = await woEnvelope(JSON.stringify(info), this.access, true)
    // Like the web client, absorb any remainder into the last part. Its
    // maximum size is just under 16 MiB, within the bounded read limit.
    const count = Math.max(1, Math.floor(file.size / PART))
    for (let i = 0; i < count; i++) {
      await state.checkAccount()
      const start = i * PART
      const last = i === count - 1
      const size = last ? file.size - start : PART
      const reply = await UploadParts.once(state, async () => {
        const bytes = await file.read(start, size)
        if (bytes.byteLength !== size) throw new Error('changed')
        const body = new rcp.MultipartForm({
          'uniqueId': unique, 'accessToken': this.access, 'fileName': file.name, 'psToken': 'undefined',
          'fileSize': String(file.size), 'totalPart': String(count), 'channel': 'wocloud', 'directoryId': this.parent,
          'partSize': String(size), 'partIndex': String(i + 1), 'fileInfo': encoded,
          'file': { contentType: file.mime, remoteFileName: file.name, contentOrPath: { content: bytes } as rcp.FileContent }
        })
        if (last) await state.vacant(file)
        await file.unchanged()
        await state.checkAccount()
        file.uploading(start)
        state.check()
        if (last) state.submitted = true
        return this.send('POST', url, { 'Origin': 'https://pan.wo.cn',
          'Referer': 'https://pan.wo.cn/', 'User-Agent': UA }, body,
          (ratio: number) => file.uploading(Math.min(file.size - 1, start + Math.floor(ratio * size))))
      })
      await state.checkAccount()
      const fid = woReceipt(reply.raw, this.parent, file.name, file.size, i + 1, count)
      if (last) this.expectedFid = fid
    }
    // The shared queue checks the fresh directory's file ID, name and size.
    // Only verifyReceipt compares the private fid, never the directory ID.
    return ''
  }
}
