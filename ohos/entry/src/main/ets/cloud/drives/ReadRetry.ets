// AGPL-3.0-only. Bounded recovery for an explicitly selected read. The
// supplied send callback is one HTTP request, never an adapter operation.
import { BusinessError } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'

export interface ReadBudget {
  attempts: number
  waited: number
  current: () => boolean
}

export interface ReadRequest {
  budget: ReadBudget
  waiting: Set<() => void>
  active: () => boolean
  confirm: () => Promise<boolean>
  send: () => Promise<rcp.Response>
}

function retryAfter(headers?: rcp.ResponseHeaders): number {
  if (!headers) return 0
  const keys = Object.keys(headers).filter((key: string) => key.toLowerCase() === 'retry-after')
  if (!keys.length) return 0
  if (keys.length !== 1) return -1
  const value = headers[keys[0]]
  const field = typeof value === 'string' ? value : value?.length === 1 ? value[0] : undefined
  if (typeof field !== 'string') return -1
  const text = field.trim()
  if (/^\d+$/.test(text)) return Number(text) * 1000
  if (!/^[A-Za-z]{3}, \d{2} [A-Za-z]{3} \d{4} \d{2}:\d{2}:\d{2} GMT$/.test(text)) return -1
  const stamp = Date.parse(text)
  if (!Number.isFinite(stamp) || new Date(stamp).toUTCString() !== text) return -1
  return Math.max(0, stamp - Date.now())
}

function transientRead(reply?: rcp.Response, failure?: Error): boolean {
  if (!reply) {
    // RCP: DNS/connect, incomplete response, timeout, missing reply,
    // send/receive failure. Never retry TLS, cancellation or a denial.
    return !!failure && [1007900006, 1007900007, 1007900018, 1007900028, 1007900052, 1007900055,
      1007900056].includes((failure as BusinessError).code)
  }
  if (![408, 425, 500, 502, 503, 504].includes(reply.statusCode)) return false
  // A provider can return a challenge, a business refusal or a login
  // error with HTTP 5xx. Only unambiguous gateway failures are retried.
  const raw = reply.toString() ?? ''
  if (raw.length > 256) return false
  const body = raw.trim()
  const prefix = /^(\d{3})\s+/.exec(body)
  if (prefix && Number(prefix[1]) !== reply.statusCode) return false
  return !body || body === '{}' ||
    /^(?:\d{3}\s+)?(?:Request Timeout|Too Early|Internal Server Error|Bad Gateway|Service (?:Temporarily )?Unavailable|Gateway Time-?out)$/i.test(body)
}

function pauseRead(waiting: Set<() => void>, delay: number): Promise<void> {
  return new Promise<void>((resolve) => {
    let timer = -1
    const resume = (): void => {
      waiting.delete(resume)
      if (timer >= 0) clearTimeout(timer)
      resolve()
    }
    waiting.add(resume)
    timer = setTimeout(resume, delay)
  })
}

export async function recoverRead(read: ReadRequest, reply?: rcp.Response, failure?: Error): Promise<rcp.Response> {
  const budget = read.budget
  const check = (): void => {
    if (!budget.current() || !read.active()) throw new Error('读取已停止，请重新打开网盘')
  }
  // All pages of a listing share two retries. Never truncate a server
  // delay: leave a long or ambiguous Retry-After to the user.
  while (budget.attempts < 2 && transientRead(reply, failure)) {
    check()
    const minimum = retryAfter(reply?.headers)
    const delay = Math.max(budget.attempts === 0 ? 2000 : 5000, minimum)
    if (minimum < 0 || delay > 10000 - budget.waited) break
    budget.attempts++
    budget.waited += delay
    await pauseRead(read.waiting, delay)
    check()
    if (!await read.confirm()) throw new Error('登录状态已变更，请重新打开网盘')
    check()
    reply = undefined
    try { reply = await read.send() }
    catch (error) { failure = error as Error }
    check()
  }
  if (reply) return reply
  throw failure ?? new Error('连接网盘失败，请稍后重试')
}
