// AGPL-3.0-only. Adapted from lib/data/providers/baidu.dart.
import { util } from '@kit.ArkTS'
import { rcp } from '@kit.RemoteCommunicationKit'
import { netdiskAgent } from '../BaiduContent'
import { BAIDU_BLOCK, FileHashes, UploadFile, wireMd5 } from './UploadFile'
import { checkUploadFlags, parseReply, pcsOrigin, replyValue, UploadFields, UploadReply, UploadSession } from './UploadSession'

function form(fields: UploadFields): string {
  return Object.keys(fields).map((key: string) =>
    encodeURIComponent(key) + '=' + encodeURIComponent(fields[key])).join('&')
}

function parameters(cookie: string): string {
  const token = /(?:^|;\s*)BDUSS=([^;\s]+)/.exec(cookie)?.[1] ?? ''
  if (!token) throw new Error('login')
  const device = util.generateRandomUUID(true).replace(/-/g, '').toUpperCase() + '|0'
  return form({ 'app_id': '250528', 'clienttype': '1', 'version': '13.15.4', 'channel': '',
    'bdstoken': wireMd5(new util.TextEncoder().encodeInto(token).buffer as ArrayBuffer),
    'devuid': device, 'cuid': device, 'freeisp': '0', 'queryfree': '2', 'apn_id': '0_0' })
}

function baiduReply(raw: string, optionalCode: boolean = false, write?: UploadSession): UploadReply {
  const data = parseReply(raw, true)
  const code = replyValue(data, 'errno') || replyValue(data, 'error_code')
  // Only an unambiguous refusal proves this write did not commit. A lost
  // response, positive receipt or conflicting status must keep the lock.
  const denied = write && ['-8', '31061', '-6'].includes(code) &&
    (data['errno'] === undefined || replyValue(data, 'errno') === code) &&
    (data['error_code'] === undefined || replyValue(data, 'error_code') === code) &&
    !data['info'] && !data['fs_id'] && !data['uploadid'] && replyValue(data, 'return_type') !== '2' &&
    !['success', 'ok', 'state'].some((key: string) => ['true', '1'].includes(String(data[key])))
  if (write && denied) {
    write.submitted = false
    throw new Error(code === '-6' ? 'login' : 'conflict')
  }
  if (code === '-6') throw new Error('login')
  if (code === '-8' || code === '31061') throw new Error('duplicate')
  if (code !== '0' && (!optionalCode || data['errno'] !== undefined || data['error_code'] !== undefined)) {
    throw new Error('refused')
  }
  checkUploadFlags(data)
  return data
}

function nodeFor(data: UploadReply): string {
  for (const key of ['servers', 'bak_servers']) {
    const nodes = data[key] as UploadReply[]
    if (!Array.isArray(nodes)) continue
    for (const node of nodes) {
      const origin = pcsOrigin(replyValue(node, 'server'))
      if (origin) return origin
    }
  }
  const origin = pcsOrigin('https://' + replyValue(data, 'host'))
  if (!origin) throw new Error('host')
  return origin
}

function neededParts(input: Object, count: number): number[] {
  if (!Array.isArray(input) || input.length > count) throw new Error('range')
  const ids = new Set<number>()
  for (const part of input as Object[]) {
    if ((typeof part !== 'string' && typeof part !== 'number') ||
      !/^(0|[1-9]\d{0,4})$/.test(String(part))) throw new Error('range')
    const index = Number(part)
    if (index >= count || ids.has(index)) throw new Error('range')
    ids.add(index)
  }
  return Array.from(ids)
}

function checkReceipt(reply: UploadReply, path: string, file: UploadFile): string {
  if (!reply || typeof reply !== 'object' || Array.isArray(reply)) throw new Error('receipt')
  checkUploadFlags(reply)
  const id = replyValue(reply, 'fs_id')
  if (!/^\d{1,32}$/.test(id)) throw new Error('receipt')
  if ((reply['path'] !== undefined && reply['path'] !== path) ||
    (reply['server_filename'] !== undefined && reply['server_filename'] !== file.name) ||
    (reply['size'] !== undefined && replyValue(reply, 'size') !== String(file.size)) ||
    (reply['isdir'] !== undefined && replyValue(reply, 'isdir') !== '0')) throw new Error('receipt')
  return id
}

export async function uploadBaidu(session: UploadSession, file: UploadFile, sums: FileHashes,
  cookie: string): Promise<string> {
  if (session.platform !== 'baidu') throw new Error('unsupported')
  const dir = session.parent === '0' || session.parent === '/' ? '' : session.parent
  const path = dir + '/' + file.name
  const params = parameters(cookie)
  const blocks = JSON.stringify(sums.blocks)
  const headers: UploadFields = { 'User-Agent': netdiskAgent, 'Content-Type': 'application/x-www-form-urlencoded' }
  await session.verifyDestination()
  // rtype=0 requests failure on conflict for both the rapid and regular paths.
  session.submitted = true
  const start = await session.send('POST', session.api + 'precreate?' + params, headers, form({
    'path': path, 'isdir': '0', 'size': String(file.size), 'autoinit': '1', 'block_list': blocks,
    'rtype': '0', 'content-md5': sums.md5, 'slice-md5': sums.slice
  }))
  const pre = baiduReply(start.raw, false, session)
  if (replyValue(pre, 'return_type') === '2') {
    return checkReceipt((pre['info'] as UploadReply) ?? pre, path, file)
  }
  const uploadId = replyValue(pre, 'uploadid')
  if (!uploadId || uploadId.length > 2048 || pre['fs_id'] !== undefined ||
    (pre['info'] && (pre['info'] as UploadReply)['fs_id'] !== undefined)) throw new Error('receipt')
  session.submitted = false
  const indexes = neededParts(pre['block_list'], sums.blocks.length)
  let origin = ''
  if (indexes.length) {
    const sign = replyValue(pre, 'uploadsign')
    const locate = 'https://d.pcs.baidu.com/rest/2.0/pcs/file?' + params + '&method=locateupload&upload_version=2.0' +
      (sign ? '&uploadsign=' + encodeURIComponent(sign) : '')
    origin = nodeFor(baiduReply((await session.send('GET', locate, { 'User-Agent': netdiskAgent })).raw, true))
    session.bindStorage(origin)
  }
  let done = file.size
  for (const index of indexes) done -= Math.min(BAIDU_BLOCK, file.size - index * BAIDU_BLOCK)
  file.uploading(done)
  for (const index of indexes) {
    const offset = index * BAIDU_BLOCK
    const data = await file.readPart(offset, Math.min(BAIDU_BLOCK, file.size - offset))
    if (wireMd5(data) !== sums.blocks[index]) throw new Error('changed')
    const block = new rcp.MultipartForm({
      'file': { contentType: 'application/octet-stream', remoteFileName: file.name, contentOrPath: { content: data } }
    })
    const url = origin + '/rest/2.0/pcs/superfile2?' + params + '&' + form({
      'method': 'upload', 'type': 'tmpfile', 'path': path, 'uploadid': uploadId, 'partseq': String(index)
    })
    const result = await session.send('POST', url, { 'User-Agent': netdiskAgent }, block,
      (ratio: number) => file.uploading(done + Math.floor((data.byteLength - 1) * ratio)))
    if (replyValue(baiduReply(result.raw, true), 'md5').toLowerCase() !== sums.blocks[index]) {
      throw new Error('checksum')
    }
    done += data.byteLength
    file.uploading(done)
  }
  await session.vacant(file)
  file.confirming()
  session.submitted = true
  const response = await session.send('POST', session.api + 'create?' + params + '&a=commit', headers, form({
    'path': path, 'isdir': '0', 'size': String(file.size), 'uploadid': uploadId, 'block_list': blocks,
    'rtype': '0', 'local_mtime': String(Math.floor(file.modified / 1000))
  }))
  return checkReceipt(baiduReply(response.raw, false, session), path, file)
}
