// Directory sizes in KiB (or formatted MB) are for display only. Read a single
// byte from an independently issued ticket before admitting a ranged transfer.
import { rcp } from '@kit.RemoteCommunicationKit'
import { independentContent } from '../cloud/ContentLinks'
import { RangePool } from './RangePool'
import { WifiAccess } from './WifiAccess'

export interface MeasuredFile {
  bytes: number
  wifi: boolean
}

function lengthField(headers: rcp.ResponseHeaders, name: string): string {
  const names = Object.keys(headers).filter((key: string) => key.toLowerCase() === name)
  if (!names.length) return ''
  const raw = headers[names[0]]
  const value = Array.isArray(raw) && raw.length === 1 ? raw[0] : raw
  if (names.length !== 1 || typeof value !== 'string' || !value.trim()) throw new Error('网盘响应不完整')
  return value.trim()
}

export async function driveLength(url: string, headers: Record<string, string>, wifi: boolean,
  current: () => boolean, purposeCopy: boolean = false): Promise<number | undefined> {
  if (!current()) throw new Error('已停止')
  if (!independentContent(url, '')) return undefined
  const fields: Record<string, string> = { 'Range': 'bytes=0-0', 'Accept-Encoding': 'identity' }
  for (const name of Object.keys(headers)) {
    if (!['User-Agent', 'Referer', 'Origin', 'Accept-Language'].includes(name) || /[\r\n]/.test(headers[name])) {
      return undefined
    }
    fields[name] = headers[name]
  }
  if (wifi && !await WifiAccess.acquire()) return undefined
  let client: rcp.Session | undefined = undefined
  let timer = -1
  let aborted = false
  const active = (): boolean => !aborted && current() && (!wifi || WifiAccess.valid())
  try {
    if (!active()) throw new Error('下载已停止或网络已变更')
    const transfer: rcp.TransferConfiguration = { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 8000 } }
    client = rcp.createSession({ requestConfiguration: { transfer } })
    const request = new rcp.Request(url, 'GET', fields)
    const refusal = purposeCopy ? RangePool.watchCopy(url, request, transfer) : undefined
    let received = 0
    const stop = (): void => {
      if (aborted) return
      aborted = true
      try { client?.cancel(request) } catch {}
    }
    timer = setInterval(() => { if (!active()) stop() }, 250)
    request.destination = (data: ArrayBuffer): void => {
      received += data.byteLength
      if (received > 1 || !active()) stop()
    }
    let reply: rcp.Response
    try { reply = await client.fetch(request) }
    catch {
      if (!current() || wifi && !WifiAccess.valid()) throw new Error('下载已停止或网络已变更')
      const reason = refusal?.()
      if (reason) throw new Error(reason)
      return undefined
    }
    if (!current() || wifi && !WifiAccess.valid()) throw new Error('下载已停止或网络已变更')
    const reason = refusal?.(reply)
    if (reason) throw new Error(reason)
    if ([401, 403, 429, 503].includes(reply.statusCode)) throw new Error('网盘暂时拒绝下载，请稍后再试')
    if (!active() || received !== 1 || reply.statusCode !== 206) return undefined
    const encoding = lengthField(reply.headers, 'content-encoding').toLowerCase()
    const length = lengthField(reply.headers, 'content-length')
    const type = lengthField(reply.headers, 'content-type').split(';')[0].trim().toLowerCase()
    const range = lengthField(reply.headers, 'content-range')
    const size = Number(/^bytes 0-0\/([1-9]\d*)$/i.exec(range)?.[1])
    if (encoding && encoding !== 'identity' || length && length !== '1' || !Number.isSafeInteger(size) ||
      /^(?:text\/html|application\/(?:json|xhtml\+xml|problem\+json)|multipart\/)/.test(type)) {
      throw new Error('网盘未返回原文件分片')
    }
    return size
  } finally {
    if (timer !== -1) clearInterval(timer)
    try { client?.close() } catch {}
    if (wifi) await WifiAccess.release()
  }
}
