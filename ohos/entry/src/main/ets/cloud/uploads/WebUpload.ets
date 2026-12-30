// AGPL-3.0-only. Web-account upload contracts from ctfile_web.dart and
// uploads/lanzou_upload.dart. Challenges are left to the official webpage.
import { rcp } from '@kit.RemoteCommunicationKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { UploadFile, MAX_PART, SelectedBytes, wireMd5 } from './UploadFile'
import { UploadParts } from './UploadParts'
import { checkUploadFlags, UploadReply, UploadSession, ossOrigin, parseReply, replyValue } from './UploadSession'

async function multipartBytes(file: UploadFile, source: SelectedBytes): Promise<rcp.GetDataCallback | rcp.FileContent> {
  const read: rcp.GetDataCallback = (limit: number) => source.read(limit)
  let content: rcp.GetDataCallback | rcp.FileContent = read
  // Multipart callbacks require HTTP/1.1 and no redirects. Earlier versions
  // cannot force HTTP/1.1, so use a bounded in-memory value there.
  if (deviceInfo.sdkApiVersion < 26) {
    if (file.size > MAX_PART) throw new Error('large')
    content = { content: await source.read(file.size) } as rcp.FileContent
  }
  return content
}

export async function uploadLanzou(session: UploadSession, file: UploadFile): Promise<string> {
  if (!session.web || session.platform !== 'lanzou') throw new Error('unsupported')
  return UploadParts.once(session, () => lanzouForm(session, file))
}

async function lanzouForm(session: UploadSession, file: UploadFile): Promise<string> {
  const source = new SelectedBytes(file)
  const content = await multipartBytes(file, source)
  const body = new rcp.MultipartForm({
    'task': '1', 'vie': '2', 've': '2', 'id': 'WU_FILE_0', 'name': file.name,
    'folder_id_bb_n': session.parent === '0' ? '-1' : session.parent.slice(2),
    'upload_file': { contentType: file.mime, remoteFileName: file.name, contentOrPath: content }
  })
  await session.checkAccount()
  file.uploading(0)
  session.check()
  session.submitted = true
  const response = await session.send('POST', 'https://pc.woozooo.com/html5up.php', {
    'Origin': 'https://pc.woozooo.com', 'Referer': 'https://pc.woozooo.com/mydisk.php',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36'
  }, body, (ratio: number) => file.uploading(Math.floor((file.size - 1) * ratio)))
  const result = parseReply(response.raw, true)
  if (Number(result['zt']) === 9) throw new Error('login')
  checkUploadFlags(result)
  const rows = result['text']
  if (Number(result['zt']) !== 1 || !Array.isArray(rows) || rows.length !== 1) throw new Error('receipt')
  const row = rows[0] as UploadReply
  checkUploadFlags(row)
  const id = replyValue(row, 'id')
  if (!/^[1-9]\d{0,23}$/.test(id) || (row['name_all'] && row['name_all'] !== file.name)) throw new Error('receipt')
  await source.complete()
  return 'f:' + id
}

export async function uploadCT(session: UploadSession, file: UploadFile): Promise<string> {
  if (!session.web || session.platform !== 'ctfile') throw new Error('unsupported')
  const checksum = wireMd5(await file.readPart(0, Math.min(1000000, file.size)))
  await session.checkAccount()
  session.submitted = true
  const task = await session.web.prepareUpload(session.workspace, session.parent, file.name, file.size, checksum)
  session.check()
  checkUploadFlags(task)
  if (Number(task['exists']) === 1 || ['true', '1'].includes(String(task['instant_upload']))) {
    const id = replyValue(task, 'id') || replyValue(task, 'fid')
    if (!/^f?[1-9]\d{0,31}$/.test(id)) throw new Error('receipt')
    return 'f' + id.replace(/^f/, '')
  }
  session.submitted = false
  const address = replyValue(task, 'uploadUrl')
  if (!address) throw new Error('reply')
  const source = new SelectedBytes(file)
  const response = await UploadParts.once(session, async () => {
    const nonce = wireMd5(cryptoFramework.createRandom().generateRandomSync(32).data.buffer as ArrayBuffer)
    await session.vacant(file)
    file.uploading(0)
    session.check()
    session.submitted = true
    return session.putCT(address, file.name, file.size, nonce, (limit: number) => source.read(limit),
      (ratio: number) => file.uploading(Math.floor((file.size - 1) * ratio)))
  })
  const reply = parseReply(response.raw, true)
  const data: UploadReply = reply['data'] ? reply['data'] as UploadReply : reply
  checkUploadFlags(reply)
  checkUploadFlags(data)
  const id = replyValue(data, 'id')
  if (Number(reply['code']) !== 200 || (data['message'] ?? reply['message']) !== 'upload complete' ||
    data['name'] !== file.name || Number(data['size']) !== file.size || !/^[1-9]\d{0,31}$/.test(id)) {
    throw new Error('receipt')
  }
  await source.complete()
  return 'f' + id
}

export async function upload115(session: UploadSession, file: UploadFile): Promise<string> {
  if (session.platform !== 'pan115') throw new Error('unsupported')
  if (file.size > 5 * 1024 * 1024 * 1024 || (deviceInfo.sdkApiVersion < 26 && file.size > MAX_PART)) throw new Error('large')
  return UploadParts.once(session, () => form115(session, file))
}

async function form115(session: UploadSession, file: UploadFile): Promise<string> {
  const init = await session.prepare115(file)
  const host = replyValue(init, 'host').replace(/^http:\/\//i, 'https://')
  const origin = ossOrigin(host, host.slice(8).split('.')[0])
  if (!origin) throw new Error('host')
  const source = new SelectedBytes(file)
  const content = await multipartBytes(file, source)
  const form = new rcp.MultipartForm({
    'name': file.name, 'key': replyValue(init, 'object'), 'policy': replyValue(init, 'policy'),
    'OSSAccessKeyId': replyValue(init, 'accessid'), 'success_action_status': '200',
    'callback': replyValue(init, 'callback'), 'signature': replyValue(init, 'signature'),
    'file': { contentType: file.mime, remoteFileName: file.name, contentOrPath: content }
  })
  await session.vacant(file)
  file.uploading(0)
  session.check()
  session.submitted = true
  const result = await session.post115(origin, form, (ratio: number) => file.uploading(Math.floor((file.size - 1) * ratio)))
  const receipt = parseReply(result.raw, true)
  const data: UploadReply = receipt['data'] ? receipt['data'] as UploadReply : receipt
  checkUploadFlags(receipt)
  checkUploadFlags(data)
  const id = replyValue(data, 'file_id') || replyValue(receipt, 'file_id')
  if (!['true', '1'].includes(String(receipt['state'])) || !/^[1-9]\d{0,31}$/.test(id) ||
    (data['file_name'] && data['file_name'] !== file.name) ||
    (data['file_size'] !== undefined && Number(data['file_size']) !== file.size)) throw new Error('receipt')
  await source.complete()
  return id
}
