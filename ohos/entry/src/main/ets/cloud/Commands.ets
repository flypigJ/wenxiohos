// AGPL-3.0-only. Port of the public c139_passcode and xunlei_kouling formats.
import { rcp } from '@kit.RemoteCommunicationKit'

export function mobileCommand(text: string): string {
  if (text.length > 2000) throw new Error('请只粘贴一条口令，最多 2000 字')
  const symbol = text.includes('/*')
  const pattern = symbol ? /\/\*([^\r\n]*?):\//g : /(?:^|[^\u4e00-\u9fa5])([\u4e00-\u9fa5]{9})(?![\u4e00-\u9fa5])/g
  const codes = new Set<string>()
  let match = pattern.exec(text)
  while (match) {
    codes.add(match[1])
    match = pattern.exec(text)
  }
  if (codes.size !== 1) throw new Error('请只保留一条移动云盘口令')
  const code = Array.from(codes)[0]
  if (!code || code.length > 128 || /[\x00-\x1f]/.test(code)) throw new Error('移动云盘口令无效')
  const remaining = text.split(symbol ? '/*' + code + ':/' : code).join('')
  const pass = /(?:提取码|访问码|密码)\s*(?:为|是)?\s*[:：=]?\s*[【\[(（]?\s*([a-zA-Z0-9]{4,8})(?![a-zA-Z0-9])/.exec(remaining)
  const inferred = /(?:^|\s)([a-z0-9]{4,8})(?=\s|$)/i.exec(remaining)
  const password = pass ? pass[1] : (inferred && !/http/i.test(inferred[1]) ? inferred[1] : '')
  // Pasted URLs treat apostrophes as delimiters and trim trailing punctuation.
  const escaped = encodeURIComponent(code).replace(/[.!'()]/g,
    (value: string) => '%' + value.charCodeAt(0).toString(16).toUpperCase())
  return 'https://yun.139.com/shareweb/?linkCode=' + escaped + (password ? '\n提取码：' + password : '')
}

interface TypeInfo {
  kouling_type?: string
}

interface Jump {
  location?: string
  ext?: TypeInfo
}

export function thunderLink(raw: string): string {
  const data = JSON.parse(raw) as Jump
  if (data.ext?.kouling_type !== 'share_page' || typeof data.location !== 'string') return ''
  const address = data.location.trim()
  const id = /^https?:\/\/pan\.xunlei\.com\/s\/([a-z0-9_-]{1,128})(?:[/?#]|$)/i.exec(address)
  if (!id) return ''
  const pass = /[?&]pwd=([a-z0-9]{1,12})(?:&|#|$)/i.exec(address)
  return 'https://pan.xunlei.com/s/' + id[1] + (pass ? '?pwd=' + pass[1] : '')
}

export class ThunderCommand {
  private session?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.session?.cancel() } catch {}
  }

  async resolve(text: string): Promise<string> {
    if (text.length > 2000 || !text.trim()) throw new Error('请输入 2000 字以内的口令')
    const original = text.trim()
    const clean = original.replace(/^[\s「」『』【】《》〈〉“”‘’"'\x60()（）\[\]{}<>.,，。;；:：!！?？、|]+|[\s「」『』【】《》〈〉“”‘’"'\x60()（）\[\]{}<>.,，。;；:：!！?？、|]+$/g, '')
    const candidates = clean && clean !== original ? [clean, original] : [original]
    for (const command of candidates) {
      if (this.stopped) throw new Error('已取消')
      const url = 'https://api-shoulei-ssl.xunlei.com/xlppc.searcher.api/jump?noredirect=1&t=20&wd=' +
        encodeURIComponent(command) + '&tn=15007414_5_dg&src=lm&ls=sm3016480&lm_extend=ctype:31'
      const session = rcp.createSession({ requestConfiguration: {
        transfer: { autoRedirect: false, timeout: { connectMs: 6000, transferMs: 10000 } }
      } })
      this.session = session
      try {
        const headers: Record<string, string> = { 'Origin': 'https://sl-m-ssl.xunlei.com', 'Accept': '*/*',
          'Referer': 'https://sl-m-ssl.xunlei.com/', 'User-Agent': 'Mozilla/5.0 AppleWebKit/537.36 Chrome/108.0.5359.215 Safari/537.36 Thunder/12.4.4.3740' }
        const res = await session.fetch(new rcp.Request(url, 'GET', headers))
        if (res.statusCode !== 200 || this.stopped) throw new Error('未取得分享地址')
        const result = thunderLink(res.toString() ?? '')
        if (result) return result
      } finally {
        this.session = undefined
        session.close()
      }
    }
    throw new Error('迅雷未返回网盘分享')
  }
}
