import { url, util, xml } from '@kit.ArkTS'
import { fileIo as fs } from '@kit.CoreFileKit'
import { rcp } from '@kit.RemoteCommunicationKit'

export interface DavItem {
  name: string
  href: string
  directory: boolean
  size: number
  modified: string
}

export interface DavAccount {
  base: string
  user: string
  auth: string
}

const QUERY: string = '<?xml version="1.0" encoding="utf-8"?>' +
  '<D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/>' +
  '<D:getlastmodified/></D:prop></D:propfind>'

function normalizePath(path: string): string {
  const pieces: string[] = []
  for (const segment of path.split('/')) {
    if (segment.length > 0) {
      pieces.push(safeName(decodeURIComponent(segment)))
    }
  }
  return '/' + pieces.join('/')
}

export function safeName(name: string): string {
  if (name.trim().length === 0 || name === '.' || name === '..' || /[\\/\x00-\x1f\x7f]/.test(name)) {
    throw new Error('名称不能为空或包含路径分隔符')
  }
  return encodeURIComponent(name)
}

export function makeAccount(address: string, user: string, password: string): DavAccount {
  const raw = address.trim()
  if (!/^https:\/\/[^/?#]+(\/[^?#]*)?$/i.test(raw) || /[\\\x00-\x1f\x7f]/.test(raw)) {
    throw new Error('请输入完整的 HTTPS 目录地址，不包含查询参数')
  }
  const endpoint = url.URL.parseURL(raw)
  if (endpoint.username || endpoint.password || !endpoint.hostname || endpoint.protocol !== 'https:') {
    throw new Error('请在独立的账号和密码框填写登录信息')
  }
  if (/[:\r\n]/.test(user) || (password.length > 0 && user.length === 0)) {
    throw new Error('请检查用户名，不能含有冒号或换行')
  }
  const path = normalizePath(endpoint.pathname)
  const base = endpoint.origin + path + (path.endsWith('/') ? '' : '/')
  const auth = user.length === 0 ? '' : 'Basic ' +
    new util.Base64Helper().encodeToStringSync(new util.TextEncoder().encodeInto(user + ':' + password))
  return { base: base, user: user, auth: auth }
}

export function parentOf(base: string, folder: string): string {
  if (!folder.startsWith(base) || folder === base) {
    return base
  }
  return folder.slice(0, folder.lastIndexOf('/', folder.length - 2) + 1)
}

// Only direct, same-origin children from the requested collection are actionable.
// Derive the visible name from the actual target, never from a server-supplied display name.
export function childOf(folder: string, raw: string, directory: boolean, size: number,
  modified: string): DavItem | undefined {
  try {
    if (/[?#\\\x00-\x1f]/.test(raw)) {
      return undefined
    }
    const target = url.URL.parseURL(raw, folder)
    if (target.username || target.password || target.origin !== url.URL.parseURL(folder).origin) {
      return undefined
    }
    const address = target.origin + normalizePath(target.pathname)
    if (!address.startsWith(folder)) {
      return undefined
    }
    const segment = address.substring(folder.length)
    if (!segment || segment.includes('/')) {
      return undefined
    }
    const isFolder = directory || target.pathname.endsWith('/')
    return {
      name: decodeURIComponent(segment), href: address + (isFolder ? '/' : ''),
      directory: isFolder, size: size, modified: modified
    }
  } catch {
    return undefined
  }
}

class ResponseFields {
  path: string = ''
  folder: boolean = false
  length: string = ''
  modified: string = ''
  status: string = ''
}

export function readDirectory(folder: string, data: ArrayBuffer): DavItem[] {
  const records: DavItem[] = []
  const seen: Set<string> = new Set<string>()
  let entry = new ResponseFields()
  let inside: boolean = false
  let hasRoot: boolean = false
  let prop = ''
  const parser = new xml.XmlPullParser(data, 'utf-8')
  const options: xml.ParseOptions = {
    supportDoctype: false,
    ignoreNameSpace: true,
    tokenValueCallbackFunction: (type: xml.EventType, info: xml.ParseInfo): boolean => {
      if (type === xml.EventType.START_TAG || type === xml.EventType.END_TAG) {
        const tag = info.getName().split(':').pop()?.toLowerCase() ?? ''
        if (type === xml.EventType.START_TAG) {
          prop = tag
          if (tag === 'multistatus') {
            hasRoot = true
          } else if (tag === 'response') {
            entry = new ResponseFields()
            inside = true
          } else if (inside && tag === 'collection') {
            entry.folder = true
          }
        } else {
          prop = ''
          if (tag === 'response' && inside) {
            inside = false
            const size = Number(entry.length)
            const row = childOf(folder, entry.path.trim(), entry.folder,
              entry.length && Number.isFinite(size) ? size : -1, entry.modified.trim())
            if (row && !seen.has(row.href) && (!entry.status || /\s2\d\d\b/.test(entry.status))) {
              records.push(row)
              seen.add(row.href)
            }
          }
        }
      } else if (inside && (type === xml.EventType.TEXT || type === xml.EventType.CDSECT ||
        type === xml.EventType.ENTITY_REFERENCE)) {
        const value = info.getText()
        if (prop === 'href') {
          entry.path += value
        } else if (prop === 'getcontentlength') {
          entry.length += value
        } else if (prop === 'getlastmodified') {
          entry.modified += value
        } else if (prop === 'status') {
          entry.status += value
        }
      }
      return true
    }
  }
  parser.parseXml(options)
  if (!hasRoot) {
    throw new Error('服务器没有返回 WebDAV 目录，请检查地址')
  }
  return records.sort((a: DavItem, b: DavItem) => {
    if (a.directory !== b.directory) {
      return a.directory ? -1 : 1
    }
    return a.name.localeCompare(b.name)
  })
}

function messageFor(code: number): string {
  if (code >= 300 && code < 400) {
    return '服务要求重定向，请直接填写最终 HTTPS 目录地址'
  }
  switch (code) {
    case 401: return '认证失败，请检查账号和应用专用密码'
    case 403: return '当前账号没有操作权限'
    case 404: return '找不到文件或目录，请刷新或检查地址'
    case 405: return '不支持此操作，或目录已经存在'
    case 409: return '目标的上级目录不存在，或操作发生冲突'
    case 412: return '目标已存在，请使用其他名称'
    case 423: return '文件被锁定，请稍后重试'
    case 507: return '服务器空间不足'
    case 207: return '服务器报告部分操作失败，请刷新检查目录'
    default: return 'WebDAV 请求失败（HTTP ' + code.toString() + '）'
  }
}

export class DavClient {
  private account: DavAccount

  constructor(account: DavAccount) {
    this.account = account
  }

  private check(target: string): void {
    if (!target.startsWith(this.account.base) || /[?#\\\x00-\x1f]/.test(target) ||
      target.split('/').some((part: string) => part === '..' || part === '.')) {
      throw new Error('路径超出当前挂载目录')
    }
  }

  private async execute(target: string, method: string, headers: rcp.RequestHeaders, content?: rcp.RequestContent,
    progress?: (total: number, sent: number) => void): Promise<rcp.Response> {
    this.check(target)
    if (this.account.auth) {
      headers['authorization'] = this.account.auth
    }
    const config: rcp.Configuration = {
      transfer: {
        autoRedirect: false,
        timeout: { connectMs: 15000, inactivityMs: 45000, transferMs: method === 'PUT' ? 3600000 : 60000 }
      }
    }
    if (progress) {
      config.tracing = { httpEventsHandler: { onUploadProgress: progress } }
    }
    const session = rcp.createSession()
    try {
      const request = new rcp.Request(target, method, headers, content)
      request.configuration = config
      const response = await session.fetch(request)
      const code = response.statusCode
      if (code < 200 || code >= 300 || (code === 207 && method !== 'PROPFIND')) {
        throw new Error(messageFor(code))
      }
      return response
    } finally {
      session.close()
    }
  }

  async list(folder: string): Promise<DavItem[]> {
    const response = await this.execute(folder, 'PROPFIND', {
      'depth': '1', 'content-type': 'application/xml; charset=utf-8'
    }, QUERY)
    const body = response.body
    if (!body || body.byteLength === 0) {
      throw new Error('服务器返回了空响应')
    }
    return readDirectory(folder, body)
  }

  async mkdir(folder: string, name: string): Promise<void> {
    await this.execute(folder + safeName(name) + '/', 'MKCOL', {})
  }

  async remove(item: DavItem): Promise<void> {
    if (item.href === this.account.base) {
      throw new Error('不能删除根目录')
    }
    await this.execute(item.href, 'DELETE', {})
  }

  async move(source: DavItem, folder: string, name: string): Promise<void> {
    const destination = folder + safeName(name) + (source.directory ? '/' : '')
    this.check(destination)
    if (destination === source.href || (source.directory && destination.startsWith(source.href))) {
      throw new Error('请更换目标目录或文件名')
    }
    await this.execute(source.href, 'MOVE', { 'destination': destination, 'overwrite': 'F' })
  }

  async upload(folder: string, uri: string, progress: (total: number, sent: number) => void): Promise<void> {
    const file = await fs.open(uri, fs.OpenMode.READ_ONLY)
    try {
      await this.execute(folder + safeName(file.name), 'PUT', {
        'if-none-match': '*', 'content-type': 'application/octet-stream'
      }, new rcp.UploadFromFile(file), progress)
    } finally {
      await fs.close(file)
    }
  }
}

// Inter-server transfers use two authenticated sessions. An origin never receives
// the other account's URL or credentials.
export const COPY_LIMIT: number = 512 * 1024 * 1024

function copyPath(account: DavAccount, target: string): void {
  const clean = url.URL.parseURL(target)
  const normalized = clean.origin + normalizePath(clean.pathname)
  if (!target.startsWith(account.base) || clean.username || clean.password ||
    (target !== normalized && target !== normalized + '/')) {
    throw new Error('路径超出当前挂载目录')
  }
}

export class DavCopy {
  private current?: rcp.Session
  private cancelled: boolean = false

  cancel(): void {
    this.cancelled = true
    try {
      this.current?.cancel()
    } catch {}
  }

  private guard(): void {
    if (this.cancelled) {
      throw new Error('已取消复制，请刷新确认目标目录')
    }
  }

  private async run(account: DavAccount, request: rcp.Request, watch?: (total: number, sent: number) => void): Promise<void> {
    this.guard()
    const config: rcp.Configuration = {
      transfer: { autoRedirect: false, timeout: { connectMs: 15000, inactivityMs: 45000, transferMs: 1800000 } }
    }
    if (watch) {
      config.tracing = { httpEventsHandler: { onUploadProgress: watch } }
    }
    request.configuration = config
    const headers: rcp.RequestHeaders = request.headers ?? {}
    if (account.auth) {
      headers['authorization'] = account.auth
    }
    request.headers = headers
    const session = rcp.createSession()
    this.current = session
    try {
      const response = await session.fetch(request)
      this.guard()
      if (response.statusCode !== 200 && response.statusCode !== 201 && response.statusCode !== 204) {
        throw new Error(messageFor(response.statusCode))
      }
    } catch (e) {
      this.guard()
      throw e as Error
    } finally {
      this.current = undefined
      session.close()
    }
  }

  async copy(source: DavAccount, item: DavItem, destination: DavAccount, folder: string, name: string,
    cacheDir: string, update: (status: string) => void): Promise<void> {
    this.guard()
    copyPath(source, item.href)
    copyPath(destination, folder)
    if (!folder.endsWith('/') || item.href === source.base) {
      throw new Error('请选择挂载点内的文件或文件夹')
    }
    const target = folder + safeName(name) + (item.directory ? '/' : '')
    if (source.base === destination.base && source.user === destination.user) {
      if (target === item.href || (item.directory && target.startsWith(item.href))) {
        throw new Error('请更换目标目录或文件名')
      }
      update('服务器正在复制…')
      const request = new rcp.Request(item.href, 'COPY', {
        'destination': target, 'overwrite': 'F', 'depth': 'infinity'
      })
      await this.run(source, request)
      return
    }
    if (item.directory || item.size < 0 || item.size > COPY_LIMIT) {
      throw new Error('跨账号复制仅支持大小已知且不超过 512 MB 的单个文件')
    }
    const path = cacheDir + '/dav-' + util.generateRandomUUID(true) + '.part'
    let file: fs.File | undefined
    try {
      file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
      const fd = file.fd
      let count = 0
      let last = -1
      update('正在下载到临时目录…')
      const get = new rcp.Request(item.href, 'GET', { 'accept-encoding': 'identity' })
      get.destination = (chunk: ArrayBuffer): void => {
        this.guard()
        if (chunk.byteLength + count > item.size || chunk.byteLength + count > COPY_LIMIT) {
          this.cancel()
          throw new Error('文件大小变化，已终止复制')
        }
        let offset = 0
        while (offset < chunk.byteLength) {
          const written = fs.writeSync(fd, offset === 0 ? chunk : chunk.slice(offset))
          if (written <= 0) {
            throw new Error('无法写入临时目录')
          }
          offset += written
        }
        count += chunk.byteLength
        const percent = Math.floor(count / Math.max(1, item.size) * 100)
        if (last !== percent) {
          update('正在下载 ' + percent.toString() + '%')
          last = percent
        }
      }
      await this.run(source, get)
      if (count !== item.size || fs.statSync(file.fd).size !== item.size) {
        throw new Error('源文件长度不符，已停止上传')
      }
      await fs.close(file)
      file = undefined
      this.guard()
      file = await fs.open(path, fs.OpenMode.READ_ONLY)
      const put = new rcp.Request(target, 'PUT', { 'if-none-match': '*', 'content-type': 'application/octet-stream' },
        new rcp.UploadFromFile(file))
      update('正在上传到目标账号…')
      await this.run(destination, put, (total: number, sent: number) => {
        if (total > 0 && !this.cancelled) {
          update('正在上传 ' + Math.min(100, Math.floor(sent / total * 100)).toString() + '%')
        }
      })
    } finally {
      if (file) {
        try { await fs.close(file) } catch {}
      }
      try { await fs.unlink(path) } catch {}
    }
  }
}
