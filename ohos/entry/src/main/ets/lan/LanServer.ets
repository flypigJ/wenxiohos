import { connection, socket } from '@kit.NetworkKit'
import { fileIo as fs, statfs } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { deviceInfo } from '@kit.BasicServicesKit'
import { LAN_HTML } from './LanPage'
import { headerEnd, LanRequest, MAX_HEADER, MAX_TEXT, privateIp, readRequest, safeUploadName, sameLan } from './LanProtocol'

export interface LanFile {
  id: string
  path: string
  name: string
  size: number
}

interface SharedInfo {
  id: string
  name: string
  size: number
}

interface SharedState {
  text: string
  files: SharedInfo[]
}

export function newId(): string {
  const bytes = cryptoFramework.createRandom().generateRandomSync(24).data
  let text = ''
  for (const byte of bytes) {
    text += byte.toString(16).padStart(2, '0')
  }
  return text
}

export function inbox(path: string): LanFile[] {
  const files: LanFile[] = []
  if (!fs.accessSync(path)) {
    fs.mkdirSync(path, true)
  }
  for (const leaf of fs.listFileSync(path)) {
    if (!/^[0-9a-f]{48}--.+/.test(leaf)) {
      continue
    }
    const target = path + '/' + leaf
    const info = fs.statSync(target)
    if (info.isFile()) {
      files.push({ id: leaf.slice(0, 48), path: target, name: leaf.slice(50), size: info.size })
    }
  }
  return files
}

function bytesOf(value: string): Uint8Array {
  return new util.TextEncoder().encodeInto(value)
}

function textOf(value: Uint8Array): string {
  return util.TextDecoder.create('utf-8').decodeToString(value)
}

function appendBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
  const data = new Uint8Array(a.length + b.length)
  data.set(a)
  data.set(b, a.length)
  return data
}

function responseHeader(status: number, size: number, type: string): string {
  return 'HTTP/1.1 ' + status.toString() + (status === 200 ? ' OK' : ' Error') + '\r\n' +
    'Content-Length: ' + size.toString() + '\r\nContent-Type: ' + type + '\r\n' +
    'Cache-Control: no-store\r\nConnection: close\r\nReferrer-Policy: no-referrer\r\n' +
    'X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n' +
    "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; " +
    "frame-ancestors 'none'; form-action 'self'; connect-src 'self'; base-uri 'none'\r\n"
}

export class LanServer {
  token: string = ''
  ip: string = ''
  prefix: number = 0
  host: string = ''
  directory: string = ''
  files: LanFile[] = []
  text: string = ''
  onFile: (item: LanFile) => void = () => {}
  onText: (message: string) => void = () => {}
  onStop: () => void = () => {}
  peers: Set<Exchange> = new Set<Exchange>()
  private server?: socket.TCPSocketServer
  private expired: boolean = false
  private timer: number = -1

  async start(dir: string): Promise<string> {
    if (deviceInfo.sdkApiVersion < 20) {
      throw new Error('局域网服务需要 HarmonyOS 6.0 或更高版本')
    }
    this.directory = dir
    const net = await connection.getDefaultNet()
    const caps = await connection.getNetCapabilities(net)
    if (!caps.bearerTypes.includes(connection.NetBearType.BEARER_WIFI) &&
      !caps.bearerTypes.includes(connection.NetBearType.BEARER_ETHERNET)) {
      throw new Error('请先连接可信的无线或有线局域网')
    }
    const properties = await connection.getConnectionProperties(net)
    const addr = properties.linkAddresses.find((item: connection.LinkAddress) =>
      privateIp(item.address.address) && item.prefixLength >= 8 && item.prefixLength <= 32)
    if (!addr || this.expired) {
      throw new Error('未找到可供同一局域网设备访问的 IPv4 地址')
    }
    this.ip = addr.address.address
    this.prefix = addr.prefixLength
    this.token = newId()
    const port = 32000 + parseInt(newId().slice(0, 4), 16) % 26500
    this.host = this.ip + ':' + port.toString()
    const server = socket.constructTCPSocketServerInstance()
    this.server = server
    server.on('error', () => this.stop())
    server.on('connect', (client: socket.TCPSocketConnection) => {
      if (this.expired || this.peers.size >= 8) {
        client.close().catch(() => {})
        return
      }
      this.peers.add(new Exchange(this, client))
    })
    await server.listen({ address: this.ip, port: port, family: 1 })
    if (this.expired) {
      await server.close()
      throw new Error('服务已关闭')
    }
    this.timer = setTimeout(() => this.stop(), 15 * 60 * 1000)
    return 'http://' + this.host + '/#' + this.token
  }

  snapshot(): string {
    const files: SharedInfo[] = []
    for (const item of this.files) {
      files.push({ id: item.id, name: item.name, size: item.size })
    }
    const state: SharedState = { text: this.text, files: files }
    return JSON.stringify(state)
  }

  stop(): void {
    if (this.expired) {
      return
    }
    this.expired = true
    this.token = ''
    clearTimeout(this.timer)
    this.files = []
    this.text = ''
    this.peers.forEach((peer: Exchange) => peer.close())
    this.peers.clear()
    if (this.server && deviceInfo.sdkApiVersion >= 20) {
      this.server.close().catch(() => {})
    }
    this.server = undefined
    this.onStop()
  }
}

class Exchange {
  private service: LanServer
  private client: socket.TCPSocketConnection
  private data = new Uint8Array(0)
  private request?: LanRequest
  private receiving?: fs.File
  private partial = ''
  private filename = ''
  private count = 0
  private timer = -1
  private responding = false
  private closed = false

  constructor(service: LanServer, client: socket.TCPSocketConnection) {
    this.service = service
    this.client = client
    this.renew()
    client.on('close', () => this.close())
    client.on('error', () => this.close())
    client.on('message', (info: socket.SocketMessageInfo) => {
      if (this.closed || this.responding) {
        return
      }
      if (!sameLan(service.ip, info.remoteInfo.address, service.prefix)) {
        this.close()
        return
      }
      try {
        this.renew()
        this.receive(new Uint8Array(info.message))
      } catch {
        this.respond(400, '请求无效，或设备存储空间不足')
      }
    })
  }

  private renew(): void {
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.close(), 30000)
  }

  close(): void {
    if (this.closed) {
      return
    }
    this.closed = true
    clearTimeout(this.timer)
    this.service.peers.delete(this)
    if (this.receiving) {
      try { fs.closeSync(this.receiving) } catch {}
    }
    if (this.partial) {
      try { fs.unlinkSync(this.partial) } catch {}
    }
    this.client.close().catch(() => {})
  }

  private respond(status: number, message: string, mime: string = 'text/plain; charset=utf-8'): void {
    this.responding = true
    const head = responseHeader(status, bytesOf(message).length, mime)
    this.client.send({ data: head + '\r\n' + message }).then(() => this.close()).catch(() => this.close())
  }

  private async sendFile(item: LanFile): Promise<void> {
    this.responding = true
    let file: fs.File | undefined
    try {
      file = await fs.open(item.path, fs.OpenMode.READ_ONLY)
      const size = fs.statSync(file.fd).size
      const head = responseHeader(200, size, 'application/octet-stream') +
        "Content-Disposition: attachment; filename*=UTF-8''" + encodeURIComponent(item.name).replace(/'/g, '%27') + '\r\n\r\n'
      await this.client.send({ data: head })
      let sent = 0
      while (!this.closed && sent < size) {
        const buf = new ArrayBuffer(Math.min(size - sent, 128 * 1024))
        const length = await fs.read(file.fd, buf)
        if (length === 0) {
          break
        }
        await this.client.send({ data: buf.slice(0, length) })
        sent += length
        this.renew()
      }
    } catch {
      // Closing an in-progress stream lets the browser identify a truncated transfer.
    } finally {
      if (file) {
        try { fs.closeSync(file) } catch {}
      }
      this.close()
    }
  }

  private prepare(req: LanRequest): boolean {
    if (!this.service.token) {
      this.close()
      return false
    }
    if (req.method === 'GET' && req.path === '/') {
      this.respond(200, LAN_HTML, 'text/html; charset=utf-8')
      return false
    }
    if (req.method === 'POST' && /^\/get\/[0-9a-f]{48}$/.test(req.path) && req.length === 52) {
      return true
    }
    if (this.service.token !== req.token) {
      this.respond(403, '配对信息已失效')
      return false
    }
    if (req.method === 'GET' && req.path === '/state') {
      this.respond(200, this.service.snapshot(), 'application/json; charset=utf-8')
      return false
    }
    if (req.method === 'POST' && req.path === '/text' && req.length > 0 && req.length <= MAX_TEXT) {
      return true
    }
    if (req.method === 'POST' && req.path.startsWith('/put/')) {
      this.filename = safeUploadName(req.path.substring(5))
      const dir = this.service.directory
      if (statfs.getFreeSizeSync(dir) < req.length + 64 * 1024 * 1024) {
        this.respond(507, '接收设备存储空间不足')
        return false
      }
      this.partial = dir + '/.partial-' + newId()
      this.receiving = fs.openSync(this.partial, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      return true
    }
    this.respond(404, '未找到对应项目')
    return false
  }

  private receive(chunk: Uint8Array): void {
    let payload = chunk
    if (!this.request) {
      const data = appendBytes(this.data, chunk)
      const at = headerEnd(data, this.data.length)
      if (at < 0) {
        if (data.length >= MAX_HEADER) {
          this.respond(431, '请求头过长')
        } else {
          this.data = data
        }
        return
      }
      this.request = readRequest(textOf(data.slice(0, at)), this.service.host)
      this.data = new Uint8Array(0)
      if (!this.prepare(this.request)) {
        return
      }
      payload = data.slice(at + 4)
    }
    const req = this.request
    if (this.count + payload.length > req.length) {
      this.respond(400, '请求长度不匹配')
      return
    }
    if (this.receiving) {
      let pos = 0
      while (pos < payload.byteLength) {
        const written = fs.writeSync(this.receiving.fd, payload.buffer.slice(payload.byteOffset + pos,
          payload.byteOffset + payload.byteLength))
        if (written <= 0) {
          throw new Error('文件写入失败')
        }
        pos += written
      }
    } else {
      this.data = appendBytes(this.data, payload)
    }
    this.count += payload.length
    if (this.count !== req.length) {
      return
    }
    if (this.receiving) {
      fs.closeSync(this.receiving)
      this.receiving = undefined
      const id = newId()
      const finalPath = this.service.directory + '/' + id + '--' + this.filename
      fs.renameSync(this.partial, finalPath)
      this.partial = ''
      this.service.onFile({ id: id, path: finalPath, name: this.filename, size: this.count })
    } else if (req.path === '/text') {
      this.service.onText(textOf(this.data))
    } else if (req.path.startsWith('/get/')) {
      if (textOf(this.data) !== 'key=' + this.service.token) {
        this.respond(403, '配对信息已失效')
        return
      }
      const item = this.service.files.find((candidate: LanFile) => candidate.id === req.path.substring(5))
      if (!item) {
        this.respond(404, '文件已取消分享')
        return
      }
      this.sendFile(item)
      return
    }
    this.respond(200, 'OK')
  }
}
