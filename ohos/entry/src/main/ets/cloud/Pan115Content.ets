// AGPL-3.0-only. Port of lib/data/providers/pan115.dart and pan115_crypto.dart.
// m115 compatibility from SheltonZhu/115driver (MIT), see assets/licenses/115driver.txt.
// CryptoFramework handles public-key operations. This envelope is specific to the
// existing provider protocol. Transport is always verified HTTPS.
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { providerContent, publicAllowed } from './ContentLinks'
import { DriveFile, exactLength } from './Files'

type PanFields = Record<string, string>
type PanResult = Record<string, Object>

const publicInfo = 'MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCGhpgMD1okxLnUMCDNLCJwP/P0UHVlKQWLHPiPCbhgITZHcZim' +
  '4mgxSWWb0SLDNZL9ta1HlErR6k02xrFyqtYzjDu2rGInUC0BCZOsln0a7wDwyOA43i5NO8LsNory6fEKbx7aT3Ji' +
  '8TZCDAfDMbhxvxOfdPMBDjxP5X3zr7cWgwIDAQAB'
const table = new Uint8Array([
  0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
  0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
  0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
  0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
  0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
  0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
  0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
  0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
  0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
])
const requestMask = new Uint8Array([0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46])
const desktop115 = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'

function deriveMask(seed: Uint8Array, length: number): Uint8Array {
  const mask = new Uint8Array(length)
  for (let i = 0; i < length; i++) {
    mask[i] = (seed[i] + table[length * i]) ^ table[length * (length - i - 1)]
  }
  return mask
}

function maskBytes(bytes: Uint8Array, mask: Uint8Array): Uint8Array {
  const head = bytes.length % 4
  for (let i = 0; i < bytes.length; i++) bytes[i] ^= mask[(i < head ? i : i - head) % mask.length]
  return bytes
}

class Pan115Codec {
  private base64: util.Base64Helper = new util.Base64Helper()
  private nonce: Uint8Array = cryptoFramework.createRandom().generateRandomSync(16).data
  private key?: cryptoFramework.PubKey

  private async transform(data: Uint8Array, request: boolean): Promise<Uint8Array> {
    if (!this.key) {
      const generator = cryptoFramework.createAsyKeyGenerator('RSA1024')
      this.key = (await generator.convertKey({ data: this.base64.decodeSync(publicInfo) }, null)).pubKey
    }
    const cipher = cryptoFramework.createCipher(request ? 'RSA1024|PKCS1' : 'RSA1024|NoPadding')
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, this.key, null)
    const block = (await cipher.doFinal({ data })).data
    if (block.length !== 128) throw new Error('115 数据长度异常')
    return block
  }

  async encode(fields: PanFields): Promise<string> {
    const input = new util.TextEncoder().encodeInto(JSON.stringify(fields))
    const bytes = new Uint8Array(16 + input.length)
    bytes.set(this.nonce)
    bytes.set(maskBytes(maskBytes(input, deriveMask(this.nonce, 4)).reverse(), requestMask), 16)
    const blocks = new Uint8Array(128 * Math.ceil(bytes.length / 117))
    for (let i = 0; i < bytes.length; i += 117) {
      blocks.set(await this.transform(bytes.slice(i, i + 117), true), 128 * (i / 117))
    }
    return this.base64.encodeToStringSync(blocks)
  }

  async read(text: string): Promise<PanResult> {
    if (!text || text.length > 65536) throw new Error('115 下载响应大小异常')
    const bytes = this.base64.decodeSync(text)
    if (!bytes.length || bytes.length % 128 !== 0) throw new Error('115 下载响应不完整')
    const decoded = new Uint8Array(bytes.length)
    let length = 0
    for (let i = 0; i < bytes.length; i += 128) {
      const block = await this.transform(bytes.slice(i, i + 128), false)
      const start = block.indexOf(0, 2) + 1
      if (block[0] !== 0 || (block[1] !== 1 && block[1] !== 2) || start < 11 || start === block.length) {
        throw new Error('115 下载数据无效')
      }
      decoded.set(block.subarray(start), length)
      length += block.length - start
    }
    if (length <= 16) throw new Error('115 没有返回下载信息')
    const data = maskBytes(maskBytes(decoded.subarray(16, length), deriveMask(decoded, 12)).reverse(), deriveMask(this.nonce, 4))
    const raw = util.TextDecoder.create('utf-8').decodeToString(data)
    return JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (token: string) => /^\d{16,}$/.test(token) ? '"' + token + '"' : token)) as PanResult
  }
}

interface Pan115Spec {
  url: string
  headers: PanFields
  bytes: number
}

function panAllowed(row: PanResult): boolean {
  if (!row || typeof row !== 'object' || Array.isArray(row) || !publicAllowed(row)) return false
  for (const key of ['state', 'success']) {
    if (row[key] !== undefined && !['1', 'true'].includes(String(row[key]))) return false
  }
  for (const key of ['errno', 'errNo', 'error_code', 'code']) {
    if (row[key] !== undefined && row[key] !== 0 && row[key] !== '0' &&
      !(key === 'code' && String(row[key]) === '200')) return false
  }
  return true
}

export class Pan115Content {
  private session?: rcp.Session
  private closed: boolean = false

  cancel(): void {
    this.closed = true
    try { this.session?.cancel() } catch {}
  }

  async direct(file: DriveFile, cookie: string, share: string = '', code: string = ''): Promise<Pan115Spec> {
    if (this.closed || file.folder || file.downloadBlocked || !/^[1-9]\d{0,31}$/.test(file.id)) throw new Error('请选择文件')
    if (!cookie || /[\r\n]/.test(cookie)) throw new Error('请重新登录网盘')
    const pick = file.grant ?? ''
    if (share ? !/^[a-zA-Z0-9]{1,128}$/.test(share) || !/^[a-zA-Z0-9]{0,12}$/.test(code) :
      !/^[a-zA-Z0-9]{1,256}$/.test(pick)) throw new Error('下载凭据缺失，请刷新目录')
    const fields: PanFields = share ? { 'share_code': share, 'receive_code': code, 'file_id': file.id } : { 'pickcode': pick }
    const codec = new Pan115Codec()
    const encoded = await codec.encode(fields)
    if (this.closed) throw new Error('已停止')
    const agent = desktop115 + (share ? ' 115Browser/27.0.5.7' : '')
    const endpoint = 'https://proapi.115.com/app/' + (share ? 'share' : 'chrome') +
      '/downurl?t=' + Math.floor(Date.now() / 1000)
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.session = session
    try {
      const response = await session.fetch(new rcp.Request(endpoint, 'POST', {
        'Cookie': cookie, 'User-Agent': agent, 'Referer': 'https://115.com/', 'Content-Type': 'application/x-www-form-urlencoded'
      }, 'data=' + encodeURIComponent(encoded)))
      if (this.closed) throw new Error('已停止')
      if (response.statusCode === 401) throw new Error('登录已过期，请重新登录')
      const body = response.toString() ?? ''
      if (response.statusCode !== 200 || body.length > 128 * 1024) throw new Error('网盘未允许读取该文件')
      const reply = JSON.parse(body) as PanResult
      if ([99, 401, 990001].includes(Number(reply['errno'] ?? reply['errNo'] ?? reply['code']))) {
        throw new Error('登录已过期，请重新登录')
      }
      if (!panAllowed(reply) || (reply['state'] !== true && reply['state'] !== 1 && reply['state'] !== '1') ||
        typeof reply['data'] !== 'string') {
        throw new Error('未获得下载授权，请在官网核对文件权限')
      }
      const rows = await codec.read(reply['data'] as string)
      if (this.closed) throw new Error('已停止')
      const entry = share ? rows : rows[file.id] as PanResult
      const bytes = exactLength(entry?.['file_size'] ?? entry?.['fs'])
      if (!panAllowed(entry) || (share && entry['fid'] === undefined && entry['file_id'] === undefined) ||
        (entry['fid'] !== undefined && String(entry['fid']) !== file.id) ||
        (entry['file_id'] !== undefined && String(entry['file_id']) !== file.id) ||
        (entry['file_name'] !== undefined && entry['file_name'] !== file.name) ||
        (!share && entry['pick_code'] && entry['pick_code'] !== pick) || bytes === undefined ||
        (entry['file_size'] !== undefined && exactLength(entry['file_size']) !== bytes) ||
        (entry['fs'] !== undefined && exactLength(entry['fs']) !== bytes) ||
        (file.exactBytes !== false && file.bytes !== bytes)) {
        throw new Error('下载信息与所选文件不匹配，请刷新后重试')
      }
      if (!panAllowed(entry['url'] as PanResult)) throw new Error('未获得下载授权，请在官网核对文件权限')
      const url = (entry['url'] as PanFields)?.['url']
      if (!providerContent(url, ['115.com', '115cdn.com', '115cdn.net', '115cdn.cn'])) {
        throw new Error('网盘未返回可信的文件地址')
      }
      const headers: PanFields = { 'User-Agent': agent, 'Referer': 'https://115.com/' }
      // CDN tickets are distinct from the login cookies. Never forward account
      // identifiers, even to a valid storage host.
      const tickets: string[] = []
      for (const ticket of response.cookies ?? []) {
        const value = ticket.value ?? ''
        if (/^acw_tc[a-zA-Z0-9_-]{0,64}$/.test(ticket.name) && /^[!-~]{1,4096}$/.test(value) &&
          !value.includes(';') && ticket.maxAge !== 0) tickets.push(ticket.name + '=' + value)
      }
      if (tickets.length) headers['Cookie'] = tickets.join('; ')
      return { url, headers, bytes }
    } finally {
      this.session = undefined
      session.close()
    }
  }
}
