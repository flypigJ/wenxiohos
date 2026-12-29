// AGPL-3.0-only. Personal upload routes from providers/{xunlei,pikpak}.dart
// and uploads/guangya_upload.dart. Login checks and browser challenges stay
// in the existing sign-in flow. A write is never replayed to obtain a grant.
import { DriveV1 } from '../drives/DriveV1'
import { duckFileMatches, Guangya } from '../drives/Guangya'
import { DriveTransport } from '../drives/Transport'
import { Login, Json, Fields, field, record } from '../drives/Protocol'
import { contentMd5 } from '../Files'
import { UploadFile, RapidFile, MAX_PART, validName } from './UploadFile'
import { ObjectSender, ObjectUpload, UploadState } from './ObjectUpload'

const V1_ROUTE = '/drive/v1/files'
const GUANGYA_UPLOAD = '/nd.bizuserres.s/v1/'

function driveReceipt(row: Json): void {
  if (row['error'] || Number(row['error_code'] ?? 0) !== 0 || Number(row['errno'] ?? 0) !== 0 ||
    (row['success'] !== undefined && !['true', '1'].includes(String(row['success']))) ||
    ['0', 'false', 'failed', 'error'].includes(String(row['state']).toLowerCase()) || row['trashed'] === true ||
    ['failed', 'error', 'canceled'].includes(String(row['status']).toLowerCase()) ||
    ['PHASE_TYPE_ERROR', 'PHASE_TYPE_FAILED', 'PHASE_TYPE_CANCELED'].includes(String(row['phase']))) {
    throw new Error('refused')
  }
}

function driveEcho(row: Json, key: string, expected: string): void {
  if (row[key] !== undefined && field(row, [key]) !== expected) throw new Error('receipt')
}

function objectId(value: string): string {
  if (!/^[A-Za-z0-9_-]{1,256}$/.test(value) || ['0', 'null', 'root', 'undefined'].includes(value)) {
    throw new Error('receipt')
  }
  return value
}

function checkDuckFile(row: Json, file: RapidFile, parent: string, id: string): void {
  if ((row['ok'] !== undefined && !['1', 'true'].includes(String(row['ok']))) ||
    ['errNo', 'errorCode'].some((key: string) => row[key] !== undefined && field(row, [key]) !== '0') ||
    /^(failed|error|denied|rejected|cancelled|canceled)$/i.test(field(row, ['status'])) ||
    /^(denied|rejected|cancelled|canceled)$/i.test(field(row, ['state']))) throw new Error('receipt')
  driveEcho(row, 'fileName', file.name)
  driveEcho(row, 'name', file.name)
  if (!duckFileMatches(row, parent, id, file.size, file.md5)) throw new Error('receipt')
  if (row['res'] === undefined) return
  const res = record(row['res'])
  driveReceipt(res)
  if (!duckFileMatches(res, parent, id, file.size, file.md5)) throw new Error('receipt')
}

export class DriveUpload {
  readonly reader: DriveV1 | Guangya
  private readonly http: DriveTransport
  private readonly login: Login
  private readonly parent: string
  private readonly send: ObjectSender

  constructor(login: Login, parent: string, send: ObjectSender) {
    if (!['xunlei', 'pikpak', 'guangya'].includes(login.platform) || login.cookie ||
      !login.access || !login.device || !login.client) throw new Error('login')
    this.login = login
    this.parent = parent === '0' ? '' : objectId(parent)
    this.send = send
    this.http = new DriveTransport(login)
    this.reader = login.platform === 'guangya' ? new Guangya(login, this.http) : new DriveV1(login, this.http)
  }

  private async v1(body: Json, id: string = ''): Promise<Json> {
    const login = this.login
    if (login.platform !== 'xunlei' && login.platform !== 'pikpak') throw new Error('unsupported')
    const headers: Fields = { 'Authorization': 'Bearer ' + login.access,
      'X-Device-Id': login.device, 'X-Client-Id': login.client }
    if (login.platform === 'xunlei') headers['X-Client-Version'] = '1.93.9'
    else {
      headers['X-Sdk-Version'] = '8.1.4'
      headers['X-Protocol-Version'] = '301'
    }
    if (login.verification) headers['X-Captcha-Token'] = login.verification
    const result = await this.http.send({ path: id ? V1_ROUTE + '/' + objectId(id) : V1_ROUTE,
      method: id ? 'GET' : 'POST', headers, body: id ? undefined : JSON.stringify(body), uploadCreate: !id })
    driveReceipt(result)
    if (Number(result['code'] ?? 0) !== 0) throw new Error('refused')
    if (result['task']) driveReceipt(record(result['task']))
    return result
  }

  private async duck(operation: string, body: Json, probe?: RapidFile): Promise<Json> {
    if (this.login.platform !== 'guangya') throw new Error('unsupported')
    let route = ''
    switch (operation) {
      case 'file': route = GUANGYA_UPLOAD + 'get_res_center_token'; break
      case 'result': route = GUANGYA_UPLOAD + 'file/get_info_by_task_id'; break
      case 'folder': route = '/userres/v1/file/create_dir'; break
      default: throw new Error('unsupported')
    }
    const response = await this.http.send({ method: 'POST', path: route, body: JSON.stringify(body),
      uploadCreate: operation !== 'result', headers: {
      'Authorization': 'Bearer ' + this.login.access, 'did': this.login.device, 'dt': '4' } })
    const code = field(response, ['code'])
    if (code === '401') throw new Error('login')
    const waiting = operation === 'result' && ['145', '146', '147', '155', '163'].includes(code)
    const rapid = operation === 'file' && code === '156'
    if (code !== '' && code !== '0' && !waiting && !rapid) throw new Error('refused')
    driveReceipt(response)
    const data = response['data'] ? record(response['data']) : response
    driveReceipt(data)
    if (probe) {
      if (!code || (response['data'] !== undefined && !response['data'])) throw new Error('receipt')
      const task = operation === 'file' ? objectId(field(data, ['taskId'])) : field(body, ['taskId'])
      const id = waiting || (operation === 'file' && !rapid) ? '' : field(data, ['fileId'])
      for (const row of response === data ? [data] : [response, data]) {
        checkDuckFile(row, probe, this.parent || '0', id)
        driveEcho(row, 'taskId', task)
        if (operation === 'file' && row['instant'] !== undefined &&
          !(rapid ? ['true', '1'] : ['false', '0']).includes(String(row['instant']))) throw new Error('receipt')
      }
    }
    if ((!waiting || probe) && response['data'] && data['code'] !== undefined && !['0', code].includes(field(data, ['code']))) {
      throw new Error('refused')
    }
    if (waiting) return {}
    if (rapid) data['instant'] = true
    else if (operation === 'file') data['instant'] = false
    return data
  }

  async folder(name: string): Promise<string> {
    if (this.login.platform === 'guangya') {
      const data = await this.duck('folder', { 'parentId': this.parent, 'dirName': name, 'failIfNameExist': true })
      driveEcho(data, 'parentId', this.parent)
      driveEcho(data, 'dirName', name)
      driveEcho(data, 'fileName', name)
      driveEcho(data, 'resType', '2')
      return objectId(field(data, ['fileId', 'id']))
    }
    const body: Json = { 'kind': 'drive#folder', 'name': name, 'parent_id': this.parent }
    if (this.login.platform === 'xunlei') body['space'] = ''
    const reply = await this.v1(body)
    const folder = reply['file'] ? record(reply['file']) : reply
    driveReceipt(folder)
    if (!reply['file'] && reply['task'] && folder['kind'] !== 'drive#folder') throw new Error('receipt')
    driveEcho(folder, 'kind', 'drive#folder')
    driveEcho(folder, 'parent_id', this.parent)
    driveEcho(folder, 'phase', 'PHASE_TYPE_COMPLETE')
    driveEcho(folder, 'name', name)
    return objectId(field(folder, ['id']))
  }

  private verifyV1(data: Json, file: UploadFile, digest: string): string {
    driveReceipt(data)
    driveEcho(data, 'name', file.name)
    driveEcho(data, 'parent_id', this.parent)
    driveEcho(data, 'size', String(file.size))
    driveEcho(data, 'kind', 'drive#file')
    if (data['hash'] && field(data, ['hash']).toUpperCase() !== digest) throw new Error('receipt')
    return objectId(field(data, ['id']))
  }

  private async create(body: Json, state: UploadState, probe?: RapidFile): Promise<Json> {
    state.submitted = true
    try {
      if (this.login.platform === 'guangya') return await this.duck('file', body, probe)
      return await this.v1(body)
    } catch (err) {
      const reason = (err as Error).message
      if (reason === 'upload-login' || reason === 'upload-verification') {
        state.submitted = false
        throw new Error(reason === 'upload-login' ? 'login' : 'verification')
      }
      throw err as Error
    }
  }

  private async uploadV1(file: UploadFile, state: UploadState, digest: string): Promise<string> {
    const thunder = this.login.platform === 'xunlei'
    const body: Json = { 'kind': 'drive#file', 'name': file.name, 'parent_id': this.parent,
      'size': thunder ? file.size : String(file.size), 'hash': digest, 'upload_type': 'UPLOAD_TYPE_RESUMABLE' }
    if (thunder) body['space'] = ''
    else {
      body['body'] = { 'duration': '', 'width': '', 'height': '' } as Json
      body['objProvider'] = { 'provider': 'UPLOAD_TYPE_UNKNOWN' } as Json
    }
    const reply = await this.create(body, state)
    state.check()
    const row = reply['file'] ? record(reply['file']) : reply
    if (!reply['file'] && (reply['task'] || !thunder)) throw new Error('receipt')
    const id = this.verifyV1(row, file, digest)
    const complete = row['phase'] === 'PHASE_TYPE_COMPLETE'
    if (!complete && (reply['resumable'] || reply['upload_type'] === 'UPLOAD_TYPE_RESUMABLE')) {
      const grant = record(record(reply['resumable'])['params'])
      const upload = new ObjectUpload(this.login, grant, this.send)
      state.reservation = id
      await upload.upload(file, state, id)
    } else if (!complete && !thunder) throw new Error('receipt')
    file.confirming()
    for (let n = 0; n < 15; n++) {
      if (n) await new Promise<void>((resolve) => setTimeout(resolve, 1000))
      await state.checkAccount()
      const data = await this.v1({}, id)
      state.check()
      if (this.verifyV1(data, file, digest) !== id) throw new Error('receipt')
      if (data['phase'] === 'PHASE_TYPE_COMPLETE' && field(data, ['size']) === String(file.size)) return id
    }
    throw new Error('pending')
  }

  // Only the verified source listing supplies this descriptor. Code 0
  // initializes an object upload without writing bytes. Code 156 can already
  // have saved the file, so a missing task or failed poll must keep the lock.
  async rapid(file: RapidFile, state: UploadState): Promise<string | undefined> {
    if (this.login.platform !== 'guangya') throw new Error('unsupported')
    const expected: RapidFile = { name: file.name, size: file.size, md5: contentMd5(file.md5) }
    if (!validName(expected.name) || !expected.md5 || !Number.isSafeInteger(expected.size) || expected.size <= 0) {
      throw new Error('range')
    }
    if (state.submitted) throw new Error('pending')
    await state.checkAccount()
    if (state.submitted) throw new Error('pending')
    const descriptor: Json = { 'fileSize': expected.size, 'md5': expected.md5 }
    const first = await this.create({
      'capacity': 2, 'name': expected.name, 'parentId': this.parent, 'res': descriptor
    }, state, expected)
    state.check()
    if (!first['instant']) {
      state.submitted = false
      return undefined
    }
    return this.finishGuangya(first, expected, state, true)
  }

  private async uploadGuangya(file: UploadFile, state: UploadState, md5: string): Promise<string> {
    const descriptor: Json = { 'fileSize': file.size, 'md5': md5 }
    const first = await this.create({
      'capacity': 2, 'name': file.name, 'parentId': this.parent, 'res': descriptor
    }, state)
    state.check()
    objectId(field(first, ['taskId']))
    driveEcho(first, 'fileName', file.name)
    driveEcho(first, 'fileSize', String(file.size))
    driveEcho(first, 'parentId', this.parent)
    if (first['md5'] && field(first, ['md5']).toLowerCase() !== md5) throw new Error('receipt')
    if (!first['instant']) {
      const grant = new ObjectUpload(this.login, first, this.send)
      await grant.upload(file, state, field(first, ['fileId']))
    }
    file.confirming()
    return this.finishGuangya(first, { name: file.name, size: file.size, md5: md5 }, state, false)
  }

  private async finishGuangya(first: Json, file: RapidFile, state: UploadState, probe: boolean): Promise<string> {
    const task = objectId(field(first, ['taskId']))
    for (let i = 0; i < (probe ? 30 : 180); i++) {
      if (i) await new Promise<void>((resolve) => setTimeout(resolve, 1000))
      await state.checkAccount()
      const row = await this.duck('result', { 'taskId': task }, probe ? file : undefined)
      state.check()
      driveEcho(row, 'taskId', task)
      const id = field(row, ['fileId'])
      if (!id) continue
      driveEcho(first, 'fileId', id)
      driveEcho(row, 'fileName', file.name)
      driveEcho(row, 'fileSize', String(file.size))
      if (!probe) driveEcho(row, 'parentId', this.parent)
      if (row['md5'] && field(row, ['md5']).toLowerCase() !== file.md5) throw new Error('receipt')
      return objectId(id)
    }
    throw new Error('pending')
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    if (file.size > MAX_PART * 9000) throw new Error('large')
    const guangya = this.login.platform === 'guangya'
    const digest = guangya ? (await file.hashes(false, true)).md5 : await file.gcid(this.login.platform)
    await state.vacant(file)
    await state.checkAccount()
    return guangya ? this.uploadGuangya(file, state, digest) : this.uploadV1(file, state, digest)
  }
}
