import { common } from '@kit.AbilityKit'
import { fileIo as fs, picker, hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { preferences } from '@kit.ArkData'
import { Secrets } from './Secrets'
import { Provider, providers } from './Providers'
import { FileOrder } from '../cloud/Files'
import { Link, libraryLink, parseLinks, publicHistory, tianyiCopyLabel, validShareCode } from './Links'

export interface BrowserDisplay {
  grid: boolean
  order: FileOrder
  reverse: boolean
}

function validDisplay(value: BrowserDisplay): boolean {
  return !!value && typeof value.grid === 'boolean' && typeof value.reverse === 'boolean' &&
    ['名称', '时间', '大小', '类型'].includes(value.order)
}

interface Origin { normalizedUrl?: string, url?: string, passcode?: string, kind?: string }
interface CloudSession { sourceLink?: Origin, mode?: string }
interface Setting { key: string, value: preferences.ValueType }
interface Original { key: string, value: preferences.ValueType, present: boolean }
interface CodeChange { key: string, code: string }
interface Section { cloudFavorites?: SavedLink[] }
interface Categories { favorites?: Section }

class SavedLink {
  alias?: string
  customName?: string
  isShareLink?: boolean
  session?: CloudSession
  url: string = ''
  sourceLink?: string
  normalizedUrl?: string
}
class UpstreamData {
  package: string = ''
  schema?: number
  classifiedVersion?: number
  categories?: Categories
  cloudFavorites: SavedLink[] = []
  favorites: SavedLink[] = []
}
class Snapshot {
  kind: string = 'wenxiohos.library.v1'
  format: string = ''
  favorites: SavedLink[] = []
  sha256: string = ''
  data?: UpstreamData
  remember: boolean = true
  compact: boolean = false
  appearance?: string
  accent: string = '#0A59F7'
}
export const colors: string[] = ['#0A59F7', '#007E74', '#6D4CC5', '#B74C33', '#36435E']

// The persisted palette is also used for solid buttons with white labels.
// Tab symbols and their small labels need separate foreground tones.
export function tabForeground(accent: string): Resource {
  switch (colors.indexOf(accent)) {
    case 1: return $r('app.color.tab_teal')
    case 2: return $r('app.color.tab_purple')
    case 3: return $r('app.color.tab_orange')
    case 4: return $r('app.color.tab_slate')
    default: return $r('app.color.link')
  }
}

function labelFor(value?: string): string {
  const name = typeof value === 'string' ? value.trim() : ''
  if (name.length > 80 || /[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]|https?:\/\/|(?:授权码|提取码|密码|口令|bearer|cookie|token|passcode|pwd|bduss)\s*[:：=\s]/i.test(name)) {
    return ''
  }
  return name
}

function savedUrl(value: string, allowCode: boolean): Link | undefined {
  if (typeof value !== 'string' || value.length > 560 || !/^https?:\/\//i.test(value) ||
    /[\x00-\x1f\x7f]|%(?:00|0a|0d)|%(?:3f|23)(?:pwd|password|passcode|pass|cookie|token|code|authorization)(?:%3d|=)/i.test(value)) return undefined
  const parsed = parseLinks(value)
  const first = parsed[0]
  if (parsed.length !== 1 || !first || first.url !== value) return undefined
  if (allowCode) return libraryLink(first)
  return publicHistory(first) ? first : undefined
}

function packLinks(items: Link[], aliases: boolean): SavedLink[] {
  const rows: SavedLink[] = []
  for (const item of items) {
    if (!savedUrl(item.url, false)) throw new Error('收藏地址无效')
    const saved = new SavedLink()
    saved.url = item.url
    const name = aliases ? labelFor(item.alias) : ''
    if (name) saved.alias = name
    rows.push(saved)
  }
  return rows
}

export class Library {
  private static changes: Promise<void> = Promise.resolve()
  private static revision: number = 0
  private db: preferences.Preferences
  private context: common.UIAbilityContext
  constructor(ctx: common.UIAbilityContext) {
    this.context = ctx
    this.db = preferences.getPreferencesSync(ctx, { name: 'wenxi_library' })
  }
  private static enqueue(action: () => Promise<void>): Promise<void> {
    const pending = Library.changes.then(action)
    Library.changes = pending.catch(() => {})
    return pending
  }

  read(key: string): Link[] {
    const raw = this.db.getSync(key, '[]')
    if (typeof raw !== 'string') throw new Error('本机列表不可用')
    const entries = JSON.parse(raw) as SavedLink[]
    if (!Array.isArray(entries) || entries.length > 100) throw new Error('本机列表不可用')
    const result: Link[] = []
    for (const entry of entries) {
      // Earlier releases treated encoded Tianyi copy labels as path bytes.
      // Keep the public address without reviving a plaintext passcode or
      // letting one obsolete row invalidate all the other local records.
      const value = entry?.url
      const copied = typeof value === 'string' && value.startsWith('https://cloud.189.cn/t/') &&
        value.includes('%') && !/[?#]/.test(value) ? tianyiCopyLabel(value) : undefined
      if (copied && (entries.some((row: SavedLink) => row?.url === copied.url) ||
        result.some((old: Link) => old.url === copied.url))) continue
      const link = savedUrl(copied?.url ?? value, false)
      if (!link || result.some((old: Link) => old.url === link.url)) throw new Error('本机列表不可用')
      if (key === 'favorites' && entry.alias !== undefined) {
        const alias = labelFor(entry.alias)
        if (!alias) throw new Error('本机收藏名称不可用')
        link.alias = alias
      }
      result.push(link)
    }
    return result
  }

  private write(settings: Setting[]): void {
    const old: Original[] = []
    try {
      for (const item of settings) {
        old.push({ key: item.key, present: this.db.hasSync(item.key), value: this.db.getSync(item.key, '') })
        this.db.putSync(item.key, item.value)
      }
      this.db.flushSync()
    } catch {
      for (const previous of old.reverse()) {
        if (previous.present) this.db.putSync(previous.key, previous.value)
        else this.db.deleteSync(previous.key)
      }
      this.db.flushSync()
      throw new Error('未能保存收藏')
    }
    Library.revision++
  }

  private codeKey(url: string): string {
    const digest = hash.createHash('sha256')
    digest.update(new util.TextEncoder().encodeInto(url).buffer as ArrayBuffer)
    return 'share.' + digest.digest()
  }

  async favoriteCodes(links: Link[]): Promise<Link[]> {
    const revision = Library.revision
    const result: Link[] = []
    for (const item of links) {
      const code = await Secrets.read(this.codeKey(item.url))
      // A delayed first load cannot replace a newer rename, removal or import.
      if (revision !== Library.revision) {
        // Opening an individual favorite must never select another URL.
        const fresh = this.read('favorites').filter((row: Link) => links.some((request: Link) => request.url === row.url))
        return this.favoriteCodes(fresh)
      }
      const link: Link = { url: item.url, label: item.label, name: item.name, platform: item.platform,
        code: validShareCode(item.platform, code) ? code : '' }
      if (item.alias) link.alias = item.alias
      result.push(link)
    }
    return result
  }

  private async commit(items: Link[], codes: CodeChange[], settings: Setting[] = []): Promise<void> {
    if (items.length > 100) throw new Error('收藏已满')
    settings.push({ key: 'favorites', value: JSON.stringify(packLinks(items, true)) })
    const undo: CodeChange[] = []
    try {
      for (const next of codes) {
        const previous = await Secrets.read(next.key)
        if (previous === next.code) continue
        if (next.code) await Secrets.put(next.key, next.code)
        else await Secrets.remove(next.key)
        undo.push({ key: next.key, code: previous })
      }
      this.write(settings)
    } catch {
      for (const saved of undo.reverse()) {
        if (saved.code) await Secrets.put(saved.key, saved.code)
        else await Secrets.remove(saved.key)
      }
      throw new Error('未能更新收藏')
    }
  }

  async favorite(link: Link, remove: boolean): Promise<void> {
    const target = savedUrl(link.url, false)
    if (!target || target.platform !== link.platform) throw new Error('无法收藏此链接')
    if (link.code && !validShareCode(link.platform, link.code)) throw new Error('请核对分享提取码')
    const code = link.code || ''
    await Library.enqueue(async () => {
      const current = this.read('favorites')
      const previous = current.find((saved: Link) => saved.url === target.url)
      if (remove && !previous) throw new Error('收藏已移除')
      const next = current.filter((saved: Link) => saved.url !== target.url)
      if (!remove) {
        if (previous?.alias) target.alias = previous.alias
        next.unshift(target)
      }
      const codes: CodeChange[] = []
      if (remove || code) codes.push({ key: this.codeKey(target.url), code: remove ? '' : code })
      await this.commit(next, codes)
    })
  }

  async renameFavorite(links: Link[], link: Link, alias: string): Promise<Link[]> {
    const target = libraryLink(link)
    const name = labelFor(alias)
    if (!target || !links.some((item: Link) => item.url === target.url)) throw new Error('收藏已移除')
    if (alias.trim() && !name) throw new Error('请输入不含链接或登录信息的名称，最多 80 字')
    let updated: Link[] = []
    await Library.enqueue(async () => {
      const current = await this.favoriteCodes(this.read('favorites'))
      const saved = current.find((row: Link) => row.url === target.url)
      if (!saved) throw new Error('收藏已移除')
      if (name && name === saved.code) throw new Error('请勿将提取码设为名称')
      saved.alias = name || undefined
      await this.commit(current, [])
      updated = current
    })
    return updated
  }

  persist(key: string, values: Link[], durable: boolean = false): void {
    if (key !== 'history') throw new Error('请使用收藏操作更新列表')
    const list = packLinks(values.filter((item: Link) => !!item && !!savedUrl(item.url, false)).slice(0, 100), false)
    if (durable) {
      this.write([{ key, value: JSON.stringify(list) }])
      return
    }
    this.db.putSync(key, JSON.stringify(list))
    this.db.flush()
  }

  // An app-local device name, independent of the phone ID and the browser's session.
  async driveDevice(): Promise<string> {
    let device = this.db.getSync('alipanDevice', '') as string
    if (/^[a-f0-9-]{36}$/i.test(device)) return device
    device = util.generateRandomUUID(true)
    this.db.putSync('alipanDevice', device)
    await this.db.flush()
    return device
  }
  option(key: string, fallback: boolean): boolean { return this.db.getSync(key, fallback) as boolean }
  background(): string {
    const value = this.db.getSync('homeBackground', '')
    if (typeof value !== 'string') throw new Error('无法读取本机背景')
    return value
  }
  saveBackground(value: string): void {
    this.write([{ key: 'homeBackground', value }])
  }
  browserDisplay(platform: string): BrowserDisplay {
    const fallback: BrowserDisplay = { grid: false, order: '名称', reverse: false }
    if (!providers.some((item: Provider) => item.id === platform)) return fallback
    try {
      const raw = this.db.getSync('browser.' + platform, '')
      if (typeof raw !== 'string' || !raw || raw.length > 128) return fallback
      const saved = JSON.parse(raw) as BrowserDisplay
      if (validDisplay(saved)) return { grid: saved.grid, order: saved.order, reverse: saved.reverse }
    } catch (_) {}
    return fallback
  }
  saveBrowserDisplay(platform: string, value: BrowserDisplay): void {
    if (!providers.some((item: Provider) => item.id === platform) || !validDisplay(value)) return
    const saved: BrowserDisplay = { grid: value.grid, order: value.order, reverse: value.reverse }
    this.write([{ key: 'browser.' + platform, value: JSON.stringify(saved) }])
  }
  driveLayout(): string {
    const saved = this.db.getSync('driveLayout', '')
    return typeof saved === 'string' ? saved : ''
  }
  saveDriveLayout(layout: string): void {
    this.write([{ key: 'driveLayout', value: layout }])
  }
  appearance(): string {
    const value = this.db.getSync('appearance', '跟随系统') as string
    return ['浅色', '深色'].includes(value) ? value : '跟随系统'
  }
  color(): string { return this.db.getSync('accent', colors[0]) as string }
  setRemember(value: boolean): void {
    const settings: Setting[] = [{ key: 'remember', value }]
    if (!value) settings.push({ key: 'history', value: '[]' })
    this.write(settings)
  }
  setOption(key: string, value: boolean | string): void {
    this.db.putSync(key, value)
    this.db.flush()
  }
  async save(): Promise<boolean> {
    const state = new Snapshot()
    state.remember = this.option('remember', true) === true
    state.compact = this.option('compact', false) === true
    const accent = this.color()
    state.accent = colors.includes(accent) ? accent : colors[0]
    state.appearance = this.appearance()
    state.favorites = packLinks(this.read('favorites'), false)
    const bytes = new util.TextEncoder().encodeInto(JSON.stringify(state))
    const p = new picker.DocumentViewPicker(this.context)
    const options = new picker.DocumentSaveOptions()
    options.newFileNames = ['wenxi-' + Date.now().toString() + '.json']
    const dest = await p.save(options)
    if (!dest.length) return false
    const file = fs.openSync(dest[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    try {
      const count = await fs.write(file.fd, bytes.buffer as ArrayBuffer)
      if (count !== bytes.byteLength) throw new Error('写入不完整')
    } finally { fs.closeSync(file) }
    return true
  }
  private imported(entry: SavedLink, upstream: boolean): Link | undefined {
    if (!entry) return undefined
    if (!upstream) return savedUrl(entry.url, false)
    const session = entry.session
    const source = session?.sourceLink
    if (entry.isShareLink === false || (session?.mode && session.mode !== 'share') ||
      (source?.kind && source.kind !== 'cloudShare')) return undefined
    const raw = source?.normalizedUrl || source?.url || entry.url || entry.sourceLink || entry.normalizedUrl
    const link = typeof raw === 'string' ? savedUrl(raw, true) : undefined
    if (!link) return undefined
    if (typeof source?.passcode === 'string' && (/^[a-z0-9]{1,12}$/i.test(source.passcode) ||
      link.platform === 'wopan' && validShareCode(link.platform, source.passcode))) {
      if (link.code && link.code !== source.passcode) return undefined
      link.code = source.passcode
    }
    const name = labelFor(entry.customName)
    if (name && name !== link.code) link.alias = name
    return link
  }

  async restore(): Promise<number> {
    const p = new picker.DocumentViewPicker(this.context)
    const opts = new picker.DocumentSelectOptions()
    opts.maxSelectNumber = 1
    const selected = await p.select(opts)
    if (!selected.length) return -1
    const file = fs.openSync(selected[0], fs.OpenMode.READ_ONLY)
    let data = ''
    try {
      const len = (await fs.stat(file.fd)).size
      if (!Number.isSafeInteger(len) || len > 4 * 1024 * 1024 || len <= 0) throw new Error('文件大小异常')
      const buffer = new ArrayBuffer(len)
      if (await fs.read(file.fd, buffer) !== len) throw new Error('文件读取不完整')
      data = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buffer))
    } finally { fs.closeSync(file) }
    const snapshot = JSON.parse(data.replace(/^\uFEFF/, '')) as Snapshot
    let entries: SavedLink[] = []
    if (snapshot.kind === 'wenxiohos.library.v1') {
      if (snapshot.format || !Array.isArray(snapshot.favorites)) throw new Error('本机备份格式无效')
      entries = snapshot.favorites
    } else if (snapshot.format === 'asterlink-backup-v2' && snapshot.data) {
      const body = snapshot.data
      if (!['com.asterlink.app', 'com.wenxi.app'].includes(body.package) ||
        (body.schema ?? 1) !== 1 || (body.classifiedVersion ?? 1) !== 1) throw new Error('备份来源或版本不匹配')
      const verifier = hash.createHash('sha256')
      // Dart's stock v2 envelope uses this field order. Reuse its exact JSON
      // number tokens: parsing a large provider ID into a JS number rounds it.
      const compact = data.replace(/"(?:[^"\\]|\\.)*"|\s+/g, (word: string) => word.startsWith('"') ? word : '')
      const prefix = '{"format":"asterlink-backup-v2","sha256":' + JSON.stringify(snapshot.sha256) + ',"data":'
      const exact = compact.startsWith(prefix) && Object.keys(snapshot).length === 3 ?
        compact.slice(prefix.length, -1) : JSON.stringify(body)
      verifier.update(new util.TextEncoder().encodeInto(exact).buffer as ArrayBuffer)
      if (verifier.digest().toLowerCase() !== snapshot.sha256) throw new Error('备份校验失败')
      entries = body.categories?.favorites?.cloudFavorites ?? body.cloudFavorites ?? []
    } else throw new Error('不支持该备份')
    if (!Array.isArray(entries) || entries.length > 2000) throw new Error('收藏列表格式不正确')
    const upstream = snapshot.format === 'asterlink-backup-v2'
    const settings: Setting[] = []
    if (!upstream) {
      if (colors.includes(snapshot.accent)) settings.push({ key: 'accent', value: snapshot.accent })
      if (typeof snapshot.remember === 'boolean') {
        settings.push({ key: 'remember', value: snapshot.remember })
        if (!snapshot.remember) settings.push({ key: 'history', value: '[]' })
      }
      if (typeof snapshot.compact === 'boolean') settings.push({ key: 'compact', value: snapshot.compact })
      if (snapshot.appearance && ['跟随系统', '浅色', '深色'].includes(snapshot.appearance)) {
        settings.push({ key: 'appearance', value: snapshot.appearance })
      }
    }
    let added = 0
    await Library.enqueue(async () => {
      const current = this.read('favorites')
      const codes: CodeChange[] = []
      for (const entry of entries) {
        const incoming = this.imported(entry, upstream)
        if (!incoming) {
          if (upstream) continue
          throw new Error('收藏地址无效')
        }
        if (current.length >= 100 || current.some((v: Link) => v.url === incoming.url)) continue
        current.push(incoming)
        if (incoming.code) codes.push({ key: this.codeKey(incoming.url), code: incoming.code })
        added++
      }
      if (added || settings.length) await this.commit(current, codes, settings)
    })
    return added
  }
}
