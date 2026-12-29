// AGPL-3.0-only. Static form fields follow upstream lanzou_protocol.dart,
// LanzouAPI (MHanL, MIT) and LanZouCloud-API (zaxtyson, MIT). No page code runs.
// This client intentionally has no access to the personal drive's cookie jar.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hostOf } from '../core/Links'
import { DriveFile } from './Files'
import { lanzouHost } from './ContentLinks'

type LanFields = Record<string, string>

interface LanForm {
  url: string
  fields: LanFields
}

interface LanResult {
  zt?: number | string
  dom?: string
  url?: string
  inf?: string | number
}

export interface LanzouTicket {
  url: string
  headers: LanFields
}

const lanAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36'
const lanError = '蓝奏未提供可用的下载地址，请在原网页核对'

function publicHost(url: string): boolean {
  if (typeof url !== 'string' || url.length > 8192 || /[\s\\#\x00-\x1f\x7f]/.test(url)) return false
  const host = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\//i.exec(url)?.[1]?.toLowerCase()
  return !!host && /\.[a-z]{2,24}$/.test(host) && !/\.(?:local|localhost|internal|lan|home|arpa|invalid)$/.test(host) &&
    host.split('.').every((label: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))
}

function official(url: string): boolean {
  return publicHost(url) && lanzouHost(hostOf(url))
}

function unescapePage(value: string): string {
  return value.replace(/&amp;/g, '&').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&nbsp;/g, ' ')
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
}

function literal(value: string): string {
  return value.replace(/\\x([0-9a-f]{2})/ig, (_all: string, hex: string) => String.fromCharCode(parseInt(hex, 16)))
    .replace(/\\\//g, '/')
}

// Only literal assignments and field references are read. Keep signs, server
// URLs and share passcodes local to the single foreground user action.
function fieldsFrom(source: string, origin: string, pass: string): LanForm {
  const parts = source.match(/<script\b[^>]*>[\s\S]*?<\/script>/gi)
  if (!parts) throw new Error(lanError)
  const script = parts.join('\n').replace(/\/\*[\s\S]*?\*\/|^\s*\/\/[^\n]*/gm, '')
  const vars = new Map<string, string>()
  const declarations = /\b(?:var|let|const)\s+([\w$]+)\s*=\s*(?:'([^'\r\n]*)'|"([^"\r\n]*)"|(\d+))\s*[,;]/g
  let variable = declarations.exec(script)
  while (variable) {
    const value = literal(variable[2] || variable[3] || variable[4] || '')
    if (value) vars.set(variable[1], value)
    variable = declarations.exec(script)
  }
  const target = /['"]?url['"]?\s*:\s*(?:'([^'\r\n]+)'|"([^"\r\n]+)"|([\w$]+))/g
  let next = target.exec(script)
  let endpoint = ''
  while (next) {
    const raw = literal(next[1] || next[2] || vars.get(next[3]) || '')
    const url = /^https:\/\//.test(raw) ? raw : origin + '/' + raw.replace(/^\.?\//, '')
    const match = /^(https:\/\/[a-z0-9.-]+)\/ajax(?:m|files?)\.php\?file=\d{1,24}$/i.exec(url)
    if (match && [origin, 'https://apifile.lanzouw.com', 'https://apifile.woozooo.com'].includes(match[1])) {
      if (endpoint && endpoint.substring(endpoint.lastIndexOf('/')) !== url.substring(url.lastIndexOf('/'))) {
        throw new Error(lanError)
      }
      endpoint = endpoint || url
    }
    next = target.exec(script)
  }
  if (!endpoint) throw new Error(lanError)
  const candidate = /['"]?data['"]?\s*:\s*\{([^{}]{1,8192})\}/g
  let hit = candidate.exec(script)
  let data: LanFields = {}
  while (hit) {
    const item: LanFields = {}
    const fields = /(?:^|,)\s*['"]?(action|sign|signs|websignkey|websign)['"]?\s*:\s*(?:'([^']*)'|"([^"]*)"|([\w$]+))\s*(?=,|$)/g
    let field = fields.exec(hit[1])
    while (field) {
      const key = field[4] || ''
      item[field[1]] = literal(field[2] || field[3] || (/^\d+$/.test(key) ? key : vars.get(key) || ''))
      field = fields.exec(hit[1])
    }
    if (item['action'] === 'downprocess' && item['sign']) data = item
    hit = candidate.exec(script)
  }
  const sign = data['sign'] || vars.get('wp_sign') || ''
  if (!sign || sign.length > 4096 || /[\x00-\x1f]/.test(sign)) throw new Error(lanError)
  const fields: LanFields = { 'action': 'downprocess', 'sign': sign, 'kd': '1' }
  if (/\bfunction\s+down_p\s*\(|type\s*=\s*['"]password/i.test(source)) {
    if (!/^[a-z0-9_-]{1,32}$/i.test(pass)) throw new Error('请填写蓝奏分享提取码')
    fields['p'] = pass
  } else {
    const signs = vars.get('ajaxdata') || data['signs'] || ''
    const key = data['websignkey'] || signs
    if (!key || key.length > 4096 || signs.length > 4096) throw new Error(lanError)
    fields['websignkey'] = key
    fields['websign'] = data['websign'] || ''
    fields['ves'] = '1'
    if (signs) fields['signs'] = signs
  }
  return { url: endpoint, fields }
}

export function lanzouFile(source: string, path: string): DriveFile | undefined {
  if (/filemoreajax\.php/i.test(source) || !/<iframe\b|downprocess|down_p\s*\(/i.test(source)) return undefined
  const title = /class=['"][^'"]*n_box_3fn[^'"]*['"][^>]*>([\s\S]{1,2048}?)<\/div>/i.exec(source)?.[1] ||
    /<title\b[^>]*>([^<]{1,2048})<\/title>/i.exec(source)?.[1]?.replace(/\s*[-—|]\s*蓝奏(?:云|网盘).*$/i, '') || ''
  const name = unescapePage(title.replace(/<[^>]+>/g, '')).trim()
  if (!name || name.length > 1024 || /[\/\\\x00-\x1f]/.test(name) || name === '蓝奏云') return undefined
  const size = /(?:文件大小|大小)\s*[:：]\s*(\d+(?:\.\d+)?)\s*([KMGT]?)(?:i?B)?\b/i.exec(source)
  const bytes = size ? Math.round(Number(size[1]) * Math.pow(1024, ['', 'K', 'M', 'G', 'T'].indexOf(size[2].toUpperCase()))) : 0
  return { id: path.replace(/^\//, '').replace(/\/$/, ''), name, bytes: Number.isSafeInteger(bytes) ? bytes : 0,
    exactBytes: false, folder: false, download: '' }
}

export class LanzouContent {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  private async read(url: string, referer: string, fields?: LanFields): Promise<string> {
    if (!this.client || this.stopped) throw new Error('已停止')
    const client = this.client
    const headers: LanFields = { 'Referer': referer, 'User-Agent': lanAgent }
    let body: string | undefined
    if (fields) {
      headers['Content-Type'] = 'application/x-www-form-urlencoded'
      headers['Origin'] = 'https://' + hostOf(referer)
      body = Object.keys(fields).map((key: string) => key + '=' + encodeURIComponent(fields[key])).join('&')
    }
    const request = new rcp.Request(url, body ? 'POST' : 'GET', headers, body)
    const bytes = new Uint8Array(body ? 65536 : 1024 * 1024)
    let count = 0
    request.destination = (chunk: ArrayBuffer) => {
      if (count + chunk.byteLength > bytes.length) {
        count = bytes.length + 1
        try { client.cancel(request) } catch {}
        return
      }
      bytes.set(new Uint8Array(chunk), count)
      count += chunk.byteLength
    }
    const result = await client.fetch(request)
    if (this.stopped) throw new Error('已停止')
    if (result.statusCode !== 200 || !count || count > bytes.length) throw new Error(lanError)
    return util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(0, count))
  }

  private async resolve(jump: string, headers: LanFields): Promise<string> {
    if (!this.client || this.stopped) throw new Error('已停止')
    const client = this.client
    let target = jump
    for (let i = 0; i < 5; i++) {
      if (!publicHost(target)) throw new Error(lanError)
      const reply = await client.fetch(new rcp.Request(target, 'HEAD', headers))
      if (this.stopped) throw new Error('已停止')
      if (reply.statusCode === 200 || reply.statusCode === 405 || reply.statusCode === 501) {
        const type = String(reply.headers['content-type'] ?? reply.headers['Content-Type'] ?? '')
        if (reply.statusCode === 200 && /text\/html|application\/json/i.test(type)) throw new Error(lanError)
        return target
      }
      if (![301, 302, 303, 307, 308].includes(reply.statusCode)) throw new Error(lanError)
      const raw = reply.headers['location'] ?? reply.headers['Location']
      const next = typeof raw === 'string' ? raw : Array.isArray(raw) && raw.length === 1 ? raw[0] : ''
      target = /^\/(?!\/)/.test(next) ? 'https://' + hostOf(target) + next : next
    }
    throw new Error(lanError)
  }

  async direct(url: string, pass: string, expectedName: string): Promise<LanzouTicket> {
    const page = url.replace(/^http:\/\//, 'https://')
    if (this.stopped || !official(page) || !/^https:\/\/[a-z0-9.-]+\/[\w-]{2,128}\/?$/i.test(page)) throw new Error(lanError)
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = client
    try {
      const origin = 'https://' + hostOf(page)
      let html = await this.read(page, origin + '/')
      if (/取消分享|文件不存在|文件已失效/.test(html)) throw new Error('蓝奏分享已失效')
      let referer = page
      const frame = /<iframe\b[^>]*\bsrc\s*=\s*["']([^"']{1,4096})["']/i.exec(html)?.[1]
      if (frame && !/function\s+down_p\s*\(|type\s*=\s*['"]password/i.test(html)) {
        const raw = unescapePage(frame)
        referer = raw.startsWith('/') ? origin + raw : raw
        if (!referer.startsWith(origin + '/') || !publicHost(referer)) throw new Error(lanError)
        html = await this.read(referer, page)
      }
      const form = fieldsFrom(html, origin, pass)
      const payload = await this.read(form.url, referer, form.fields)
      let data: LanResult
      try { data = JSON.parse(payload) as LanResult } catch { throw new Error(lanError) }
      if (Number(data.zt) !== 1) throw new Error('请检查蓝奏分享状态或提取码')
      if (typeof data.inf === 'string' && !/^(?:0|1|null|undefined|ok|success|成功)?$/i.test(data.inf.trim()) &&
        unescapePage(data.inf).trim() !== expectedName.trim()) throw new Error('文件名已变化，请刷新目录')
      const base = (data.dom ?? '').replace(/\/$/, '').replace(/^http:\/\//, 'https://')
      const path = data.url ?? ''
      if (!official(base + '/') || !/^https:\/\/[a-z0-9.-]+$/i.test(base) || !path || path === '0' || path.startsWith('/') ||
        path.includes('://') || /(?:^|\/)\.\.(?:\/|$)/.test(path)) throw new Error(lanError)
      const headers: LanFields = { 'Referer': origin + '/', 'User-Agent': lanAgent }
      return { url: await this.resolve(base + '/file/' + path, headers), headers }
    } finally {
      this.client = undefined
      client.close()
    }
  }
}
