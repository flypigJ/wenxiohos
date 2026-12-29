import { fileIo as fs } from '@kit.CoreFileKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { connection } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { hlsHost, Piece, playlist, Playlist, publicIP } from './Playlist'
import { Download, Phase, sample } from './TransferModel'

const MAX_CHUNK = 128 * 1024 * 1024
const MAX_INDEX = 1024 * 1024

// Foreground VOD downloader. No user headers, redirects or key requests.
// The in-memory session retains the last complete segment offset across pauses.
export class Hls {
  private item: Download
  private source: string
  private session?: rcp.Session
  private plan?: Playlist
  private dns: rcp.StaticDnsRule[] = []
  private index: number = 0
  private offset: number = 0
  private stopped: boolean = false
  private work?: Promise<boolean>
  private problem: string = ''

  constructor(source: string, item: Download) {
    hlsHost(source)
    this.source = source
    this.item = item
  }

  private async guard(): Promise<void> {
    if (this.stopped) throw new Error('暂停')
    if (!this.item.wifi) return
    const caps = await connection.getNetCapabilities(await connection.getDefaultNet())
    if (!caps.bearerTypes.includes(connection.NetBearType.BEARER_WIFI)) {
      this.problem = '需要 Wi-Fi，连接后请重试'
      throw new Error('等待 Wi-Fi')
    }
  }

  private async resolve(): Promise<void> {
    const host = hlsHost(this.source)
    this.problem = '无法获取公网地址'
    const addresses = await connection.getAddressesByName(host)
    const ips = addresses.map((a: connection.NetAddress) => a.address).filter((s: string) => publicIP(s))
    if (!ips.length || ips.length !== addresses.length) throw new Error('非公网地址')
    this.dns = [{ host: host, port: 443, ipAddresses: ips }]
  }

  private async get(url: string, part: Piece | undefined,
    sink: (chunk: ArrayBuffer) => Promise<void>): Promise<void> {
    await this.guard()
    if (this.stopped || !this.session) throw new Error('已停止')
    const req = new rcp.Request(url)
    req.configuration = {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 180000 } },
      dns: { dnsRules: this.dns },
      proxy: 'no-proxy'
    }
    if (part && part.length > 0) req.transferRange = { from: part.offset, to: part.offset + part.length - 1 }
    const limit = part ? part.length || MAX_CHUNK : MAX_INDEX
    let count = 0
    let pending: Promise<void> = Promise.resolve()
    let failed = false
    req.destination = (chunk: ArrayBuffer): Promise<void> => {
      count += chunk.byteLength
      if (count > limit || this.stopped) {
        this.problem = '分片或播放列表超过大小限制'
        failed = true
        this.session?.cancel()
        return pending
      }
      pending = pending.then(async () => {
        if (!failed && !this.stopped) await sink(chunk)
      }).catch(() => {
        failed = true
        this.problem = '写入分片失败，请检查剩余空间'
        this.session?.cancel()
      })
      return pending
    }
    try {
      const res = await this.session.fetch(req)
      await pending
      if (failed || this.stopped) throw new Error('未完成')
      if (part && part.length > 0) {
        const range = String(res.headers['content-range'] || res.headers['Content-Range'] || '')
        const expected = 'bytes ' + part.offset + '-' + (part.offset + part.length - 1) + '/'
        if (res.statusCode !== 206 || count !== part.length || !range.toLowerCase().startsWith(expected)) {
          this.problem = '服务器未按要求返回分片'
          throw new Error('范围错误')
        }
      } else if (res.statusCode !== 200 || count === 0) {
        this.problem = '获取分片或列表失败，HTTP ' + res.statusCode
        throw new Error('请求失败')
      }
    } finally {
      await pending
    }
  }

  private async load(): Promise<Playlist> {
    let url = this.source
    for (let level = 0; level < 3; level++) {
      const bytes = new Uint8Array(MAX_INDEX)
      let size = 0
      this.problem = '无法读取播放列表'
      await this.get(url, undefined, async (chunk: ArrayBuffer) => {
        bytes.set(new Uint8Array(chunk), size)
        size += chunk.byteLength
      })
      try {
        const plan = playlist(url, util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(0, size)))
        if (!plan.variant) return plan
        url = plan.variant
      } catch (e) {
        this.problem = (e as Error).message
        throw new Error('解析失败')
      }
    }
    this.problem = '播放列表嵌套过深'
    throw new Error('嵌套过深')
  }

  private async writePart(fd: number, part: Piece, ext: string): Promise<void> {
    const head = new Uint8Array(12)
    let written = 0
    const start = Date.now()
    this.problem = '读取分片失败，可重试或重新解析'
    await this.get(part.source, part, async (chunk: ArrayBuffer) => {
      if (written < head.length) head.set(new Uint8Array(chunk).subarray(0, head.length - written), written)
      if (await fs.write(fd, chunk, { offset: this.offset + written }) !== chunk.byteLength) throw new Error('写入失败')
      written += chunk.byteLength
      sample(this.item, this.offset + written, Date.now())
      if (this.item.limit > 0) {
        const until = start + written * 1000 / (1024 * this.item.limit)
        while (Date.now() < until && !this.stopped) {
          await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), Math.min(150, until - Date.now())) })
        }
      }
    })
    const box = String.fromCharCode(head[4], head[5], head[6], head[7])
    if (ext === '.ts' ? head[0] !== 0x47 || written % 188 !== 0 :
      !['ftyp', 'moof', 'styp', 'sidx', 'emsg', 'prft'].includes(box)) {
      this.problem = '仅支持 MPEG-TS 或分片 MP4 视频'
      throw new Error('格式不符')
    }
    this.offset += written
  }

  private async download(path: string): Promise<boolean> {
    try {
      await this.guard()
      await this.resolve()
      this.session = rcp.createSession()
      if (!this.plan) this.plan = await this.load()
      if (this.stopped) return false
      const plan = this.plan
      this.problem = '无法写入文件'
      const file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
      try {
        if ((await fs.stat(file.fd)).size < this.offset) {
          this.index = 0
          this.offset = 0
        }
        await fs.truncate(file.fd, this.offset)
        while (this.index < plan.pieces.length && !this.stopped) {
          this.item.detail = '分片 ' + (this.index + 1) + '/' + plan.pieces.length
          await this.writePart(file.fd, plan.pieces[this.index], plan.extension)
          this.index++
        }
        if (this.stopped) return false
        await fs.truncate(file.fd, this.offset)
        await fs.fsync(file.fd)
        return true
      } finally {
        await fs.close(file.fd)
      }
    } catch (_) {
      this.item.detail = this.problem || '网络不可用，请重试'
      return false
    } finally {
      this.session?.close()
      this.session = undefined
      this.item.received = this.offset
      this.item.rate = 0
    }
  }

  extension(): string {
    return this.plan?.extension || '.ts'
  }

  start(path: string): Promise<boolean> {
    this.stopped = false
    this.item.phase = Phase.Running
    this.item.sampleTime = 0
    this.item.detail = '解析播放列表'
    this.work = this.download(path)
    return this.work
  }

  paused(): boolean {
    return this.stopped
  }

  async pause(): Promise<void> {
    this.stopped = true
    try {
      this.session?.cancel()
    } catch (_) {
      // Requests may have completed while the pause action was in flight.
    }
    if (this.work) await this.work
    this.item.detail = ''
  }
}
