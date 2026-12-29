import { common } from '@kit.AbilityKit'
import { fileIo as fs, picker, hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { preferences } from '@kit.ArkData'
import { Secrets } from './Secrets'
import { Link, parseLinks, publicHistory } from './Links'

interface Origin { normalizedUrl: string }
interface CloudSession { sourceLink?: Origin }
interface Section { cloudFavorites?: SavedLink[] }
interface Categories { favorites?: Section }

class SavedLink {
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

export class Library {
  private db: preferences.Preferences
  private context: common.UIAbilityContext
  constructor(ctx: common.UIAbilityContext) {
    this.context = ctx
    this.db = preferences.getPreferencesSync(ctx, { name: 'wenxi_library' })
  }
  private links(values: SavedLink[]): Link[] {
    const arr: Link[] = []
    if (!Array.isArray(values)) return arr
    for (const entry of values.slice(0, 300)) {
      const value = entry?.session?.sourceLink?.normalizedUrl || entry?.url || entry?.sourceLink || entry?.normalizedUrl
      if (typeof value !== 'string' || value.length > 512) continue
      const link = parseLinks(value)[0]
      if (link && publicHistory(link) && !arr.some((v: Link) => v.url === link.url)) arr.push(link)
    }
    return arr
  }
  read(key: string): Link[] {
    const raw = this.db.getSync(key, '[]') as string
    return this.links(JSON.parse(raw) as SavedLink[])
  }
  private codeKey(url: string): string {
    const digest = hash.createHash('sha256')
    digest.update(new util.TextEncoder().encodeInto(url).buffer as ArrayBuffer)
    return 'share.' + digest.digest()
  }

  async favoriteCodes(links: Link[]): Promise<Link[]> {
    const result: Link[] = []
    for (const item of links) {
      let code = ''
      try { code = await Secrets.read(this.codeKey(item.url)) } catch {}
      result.push({ url: item.url, label: item.label, name: item.name, platform: item.platform,
        code: /^[a-z0-9]{1,12}$/i.test(code) ? code : '' })
    }
    return result
  }

  async favorite(link: Link, remove: boolean): Promise<void> {
    if (!publicHistory(link)) throw new Error('无法收藏此链接')
    const alias = this.codeKey(link.url)
    if (remove) await Secrets.remove(alias)
    else if (/^[a-z0-9]{1,12}$/i.test(link.code)) await Secrets.put(alias, link.code)
  }

  persist(key: string, values: Link[]): void {
    const list = values.filter(publicHistory).slice(0, 100).map((link: Link): SavedLink => {
      const item = new SavedLink()
      item.url = link.url
      return item
    })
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
  appearance(): string {
    const value = this.db.getSync('appearance', '跟随系统') as string
    return ['浅色', '深色'].includes(value) ? value : '跟随系统'
  }
  color(): string { return this.db.getSync('accent', colors[0]) as string }
  setOption(key: string, value: boolean | string): void {
    this.db.putSync(key, value)
    this.db.flush()
  }
  async save(): Promise<boolean> {
    const p = new picker.DocumentViewPicker(this.context)
    const options = new picker.DocumentSaveOptions()
    options.newFileNames = ['wenxi-' + Date.now().toString() + '.json']
    const dest = await p.save(options)
    if (!dest.length) return false
    const state = new Snapshot()
    state.remember = this.option('remember', true)
    state.compact = this.option('compact', false)
    state.accent = this.color()
    state.appearance = this.appearance()
    state.favorites = JSON.parse(this.db.getSync('favorites', '[]') as string) as SavedLink[]
    const file = fs.openSync(dest[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    try {
      const bytes = new util.TextEncoder().encodeInto(JSON.stringify(state))
      const count = await fs.write(file.fd, bytes.buffer as ArrayBuffer)
      if (count !== bytes.byteLength) throw new Error('写入不完整')
    } finally { fs.closeSync(file) }
    return true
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
      if (len > 4 * 1024 * 1024 || len === 0) throw new Error('文件大小异常')
      const buffer = new ArrayBuffer(len)
      if (await fs.read(file.fd, buffer) !== len) throw new Error('文件读取不完整')
      data = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buffer))
    } finally { fs.closeSync(file) }
    const snapshot = JSON.parse(data) as Snapshot
    let entries: SavedLink[] = []
    if (snapshot.kind === 'wenxiohos.library.v1' && Array.isArray(snapshot.favorites)) {
      entries = snapshot.favorites
    } else if (snapshot.format === 'asterlink-backup-v2' && snapshot.data) {
      const body = snapshot.data
      if (!['com.asterlink.app', 'com.wenxi.app'].includes(body.package) ||
        (body.schema ?? 1) !== 1 || (body.classifiedVersion ?? 1) !== 1) throw new Error('备份来源或版本不匹配')
      const verifier = hash.createHash('sha256')
      verifier.update(new util.TextEncoder().encodeInto(JSON.stringify(body)).buffer as ArrayBuffer)
      if (verifier.digest().toLowerCase() !== snapshot.sha256) throw new Error('备份校验失败')
      entries = body.categories?.favorites?.cloudFavorites ?? body.cloudFavorites ?? []
    } else throw new Error('不支持该备份')
    const old = this.read('favorites')
    const merged = this.links((old as SavedLink[]).concat(entries)).slice(0, 100)
    if (snapshot.kind === 'wenxiohos.library.v1') {
      if (colors.includes(snapshot.accent)) this.db.putSync('accent', snapshot.accent)
      if (typeof snapshot.remember === 'boolean') {
        this.db.putSync('remember', snapshot.remember)
        if (!snapshot.remember) this.db.putSync('history', '[]')
      }
      if (typeof snapshot.compact === 'boolean') this.db.putSync('compact', snapshot.compact)
      if (snapshot.appearance && ['跟随系统', '浅色', '深色'].includes(snapshot.appearance)) {
        this.db.putSync('appearance', snapshot.appearance)
      }
    }
    this.persist('favorites', merged)
    return merged.length - old.length
  }
}
