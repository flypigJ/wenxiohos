import { pressLight } from '../core/TouchLight'
import { rcp } from '@kit.RemoteCommunicationKit'
import { common } from '@kit.AbilityKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { displaySize } from '../transfers/TransferModel'
import { githubRoute } from './Files'

const MIB = 1024 * 1024
const MAX_BYTES = 256 * MIB
const MAX_ENTRIES = 500
const MAX_SELECTED = 200

interface TreeItem {
  path: string
  mode: string
  type: string
  sha: string
  size: number
}
interface GitTree {
  truncated: boolean
  tree: TreeItem[]
}
interface TreeRef {
  sha: string
}
interface CommitBody {
  tree: TreeRef
}
interface GitCommit {
  sha: string
  commit: CommitBody
}
interface Choice {
  name: string
  size: number
  url: string
  unavailable: string
}

function pathValid(value: string): boolean {
  if (!value || value.length > 1000 || /[\\:*?"<>|\x00-\x1F\x7F\u202a-\u202e\u2066-\u2069]/.test(value)) return false
  for (const name of value.split('/')) {
    if (!name || name === '.' || name === '..' || /[. ]$/.test(name) ||
      /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) return false
  }
  return true
}

function listChoices(tree: GitTree, prefix: string): Choice[] {
  if (tree.truncated !== false) throw new Error('GitHub 截断了文件列表，请选择更小的子目录')
  const choices: Choice[] = []
  const names = new Set<string>()
  for (const item of tree.tree) {
    if (item.type === 'tree') continue
    const path = item.path
    const key = path.toLowerCase()
    let unavailable = ''
    if (item.type !== 'blob' || !['100644', '100755'].includes(item.mode)) unavailable = '链接或子模块'
    else if (!pathValid(path) || names.has(key)) unavailable = '路径不兼容或重名'
    else if (!Number.isSafeInteger(item.size) || item.size < 0) unavailable = '大小未知'
    else if (item.size > 64 * MIB) unavailable = '单文件超过 64 MB'
    const uri = unavailable ? '' : prefix + path.split('/').map((p: string) => encodeURIComponent(p)).join('/')
    choices.push({ name: path, size: item.size || 0, url: uri, unavailable: unavailable })
    names.add(key)
    if (choices.length > MAX_ENTRIES) throw new Error('目录超过 500 项，请进入子目录后导出')
  }
  if (!choices.length) throw new Error('此目录没有可导出的文件')
  return choices
}

// Sequential ZIP32 STORE writer. Entries have UTF-8 names and trailing data
// descriptors, so a source file never has to be buffered in memory or run.
function crcTable(): Uint32Array {
  const table = new Uint32Array(256)
  for (let i = 0; i < 256; ++i) {
    let value = i
    for (let bit = 0; bit < 8; ++bit) value = (value & 1) ? (value >>> 1) ^ 0xedb88320 : value >>> 1
    table[i] = value >>> 0
  }
  return table
}
const CRC = crcTable()

class Archive {
  private size: number = 0
  private central: ArrayBuffer[] = []
  private handle: number
  private offset: number = 0
  private name: Uint8Array = new Uint8Array(0)
  private crc: number = 0
  private length: number = 0

  constructor(fd: number) {
    this.handle = fd
  }

  private async write(bytes: ArrayBuffer): Promise<void> {
    if (await fs.write(this.handle, bytes) !== bytes.byteLength) throw new Error('写入不完整，请检查剩余空间')
    this.size += bytes.byteLength
  }

  private header(central: boolean): ArrayBuffer {
    const bytes = new ArrayBuffer((central ? 46 : 30) + this.name.length)
    const view = new DataView(bytes)
    view.setUint32(0, central ? 0x02014b50 : 0x04034b50, true)
    const begin = central ? 6 : 4
    if (central) {
      view.setUint16(4, 20, true)
      view.setUint32(16, (this.crc ^ 0xffffffff) >>> 0, true)
      view.setUint32(20, this.length, true)
      view.setUint32(24, this.length, true)
      view.setUint32(42, this.offset, true)
    }
    view.setUint16(begin, 20, true)
    view.setUint16(begin + 2, 0x0808, true)
    view.setUint16(begin + 8, 33, true)
    view.setUint16(begin + 22, this.name.length, true)
    new Uint8Array(bytes, central ? 46 : 30).set(this.name)
    return bytes
  }

  async begin(path: string): Promise<void> {
    if (!pathValid(path)) throw new Error('无法写入该路径')
    this.name = new util.TextEncoder().encodeInto(path)
    this.offset = this.size
    this.crc = 0xffffffff
    this.length = 0
    await this.write(this.header(false))
  }

  async chunk(buffer: ArrayBuffer): Promise<void> {
    const data = new Uint8Array(buffer)
    let crc = this.crc
    for (let i = 0; i < data.length; i++) crc = (crc >>> 8) ^ CRC[(crc ^ data[i]) & 255]
    this.crc = crc
    this.length += data.length
    await this.write(buffer)
  }

  async end(expected: number): Promise<void> {
    if (this.length !== expected) throw new Error('下载大小与 GitHub 目录记录不符')
    const bytes = new ArrayBuffer(16)
    const view = new DataView(bytes)
    view.setUint32(0, 0x08074b50, true)
    view.setUint32(4, (this.crc ^ 0xffffffff) >>> 0, true)
    view.setUint32(8, this.length, true)
    view.setUint32(12, this.length, true)
    await this.write(bytes)
    this.central.push(this.header(true))
  }

  async finish(): Promise<void> {
    const start = this.size
    for (const header of this.central) await this.write(header)
    const bytes = new ArrayBuffer(22)
    const view = new DataView(bytes)
    view.setUint32(0, 0x06054b50, true)
    view.setUint16(8, this.central.length, true)
    view.setUint16(10, this.central.length, true)
    view.setUint32(12, this.size - start, true)
    view.setUint32(16, start, true)
    await this.write(bytes)
  }
}

class RepoJob {
  private session: rcp.Session = rcp.createSession()
  cancelled: boolean = false
  revision: string = ''
  label: string = ''
  private problem: string = ''

  cancel(): void {
    this.cancelled = true
    try {
      this.session.cancel()
    } catch (_) {
      // Nothing left to abort.
    }
  }

  close(): void {
    this.session.close()
  }

  private async request(url: string, max: number, receive: (data: ArrayBuffer) => Promise<void>): Promise<void> {
    if (this.cancelled) throw new Error('已取消')
    if (!/^https:\/\/(?:api\.github\.com|raw\.githubusercontent\.com)\//.test(url)) throw new Error('非 GitHub 地址')
    const req = new rcp.Request(url)
    req.configuration = { transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 120000 } } }
    req.headers = { 'User-Agent': 'wenxiohos', 'Accept-Encoding': 'identity' }
    let total = 0
    this.problem = ''
    let pending: Promise<void> = Promise.resolve()
    req.destination = (bytes: ArrayBuffer): Promise<void> => {
      total += bytes.byteLength
      if (total > max) {
        this.problem = '响应超出大小限制，可能是 Git LFS 文件或目录过大'
        this.session.cancel()
        return pending
      }
      pending = pending.then(async () => {
        if (!this.cancelled && !this.problem) await receive(bytes)
      }).catch(() => {
        this.problem = '无法写入缓存，请检查剩余空间'
        this.session.cancel()
      })
      return pending
    }
    try {
      const response = await this.session.fetch(req)
      if (response.statusCode !== 200) {
        this.problem = response.statusCode === 403 || response.statusCode === 429 ?
          'GitHub 暂时限制匿名请求，请稍后重试' : 'GitHub 返回 HTTP ' + response.statusCode
      }
    } catch (_) {
      if (!this.problem) this.problem = '无法连接 GitHub，请稍后重试'
    } finally {
      await pending
    }
    if (this.cancelled) throw new Error('已取消')
    if (this.problem) throw new Error(this.problem)
  }

  private async text(url: string): Promise<string> {
    const buffer = new Uint8Array(3 * MIB)
    let used = 0
    await this.request(url, buffer.length, async (bytes: ArrayBuffer) => {
      buffer.set(new Uint8Array(bytes), used)
      used += bytes.byteLength
    })
    return util.TextDecoder.create('utf-8').decodeToString(buffer.subarray(0, used))
  }

  async plan(source: string, folder: string): Promise<Choice[]> {
    const route = githubRoute(source)
    if (route.release || /^https?:\/\/(?:www\.)?github\.com\/[^/]+\/[^/]+\/blob\//i.test(source)) {
      throw new Error('请打开仓库或子目录再导出')
    }
    const root = folder || route.root
    if (root && !pathValid(root)) throw new Error('无效目录')
    const parts = root ? root.split('/') : []
    if (parts.length > 16) throw new Error('目录层级超过 16 层')
    const repo = route.base.replace('https://api.github.com/repos/', '')
    if (!pathValid(repo)) throw new Error('无效仓库名')
    this.label = (parts.length ? parts[parts.length - 1] : repo.split('/')[1]).slice(0, 48)
    const ref = route.ref ? '&sha=' + encodeURIComponent(route.ref) : ''
    const branch = JSON.parse(await this.text(route.base + '/commits?per_page=1' + ref)) as GitCommit[]
    if (!branch.length || !/^[a-f0-9]{40}$/.test(branch[0].sha)) throw new Error('仓库为空或找不到分支')
    this.revision = branch[0].sha
    let tree = branch[0].commit.tree.sha
    const api = route.base + '/git/trees/'
    for (const part of parts) {
      const level = JSON.parse(await this.text(api + tree)) as GitTree
      if (level.truncated) throw new Error('GitHub 截断了上级目录，请改用较小的仓库')
      const dir = level.tree.find((entry: TreeItem) => entry.type === 'tree' && entry.path === part)
      if (!dir) throw new Error('该版本中找不到目录')
      tree = dir.sha
    }
    const listing = JSON.parse(await this.text(api + tree + '?recursive=1')) as GitTree
    const dirPath = parts.map((part: string) => encodeURIComponent(part)).join('/')
    const prefix = 'https://raw.githubusercontent.com/' + repo + '/' + this.revision + '/' + (dirPath ? dirPath + '/' : '')
    return listChoices(listing, prefix)
  }

  async archive(path: string, list: Choice[], update: (index: number, total: number, name: string) => void): Promise<void> {
    const output = await fs.open(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    try {
      const zip = new Archive(output.fd)
      let done = 0
      for (let i = 0; i < list.length; i++) {
        const file = list[i]
        if (this.cancelled) throw new Error('已取消')
        update(i, done, file.name)
        await zip.begin(file.name)
        let offset = 0
        let last = Date.now()
        await this.request(file.url, file.size, async (chunk: ArrayBuffer) => {
          await zip.chunk(chunk)
          offset += chunk.byteLength
          if (Date.now() - last >= 200) {
            update(i, done + offset, file.name)
            last = Date.now()
          }
        })
        await zip.end(file.size)
        done += file.size
        update(i + 1, done, file.name)
      }
      await zip.finish()
      await fs.fsync(output.fd)
    } finally {
      await fs.close(output.fd)
    }
  }
}

@Component
export struct RepoExport {
  @Prop @Watch('dismiss') source: string
  @Prop @Watch('dismiss') folder: string = ''
  @State private opened: boolean = false
  @State private rows: Choice[] = []
  @State private selected: string[] = []
  @State private search: string = ''
  @State private error: string = ''
  @State private progress: number = 0
  @State private stage: string = ''
  @State private status: string = ''
  @State private title: string = ''
  @State private current: string = ''
  @State private revision: string = ''
  private job?: RepoJob

  aboutToDisappear(): void {
    this.dismiss()
  }

  private dismiss(): void {
    this.opened = false
    const old = this.job
    this.job = undefined
    if (old) {
      old.cancel()
      old.close()
    }
  }

  private async show(): Promise<void> {
    this.dismiss()
    this.search = ''
    this.revision = ''
    this.error = ''
    this.progress = 0
    this.title = ''
    this.current = ''
    this.rows = []
    this.selected = []
    this.status = '正在获取 GitHub 公开目录'
    this.stage = 'read'
    this.opened = true
    const job = new RepoJob()
    this.job = job
    try {
      const choices = await job.plan(this.source, this.folder)
      if (job !== this.job) return
      this.title = job.label
      this.revision = job.revision.slice(0, 8)
      this.rows = choices
      this.selected = choices.filter((row: Choice) => !row.unavailable).map((row: Choice) => row.name)
      this.status = ''
      this.stage = 'choose'
    } catch (e) {
      if (job !== this.job) return
      this.status = ''
      this.error = this.describe(e as Error)
      this.stage = 'error'
    }
  }

  private describe(err: Error): string {
    const message = err.message || ''
    return /[\u4e00-\u9fff]/.test(message) && !message.includes('://') ? message : '导出未完成，请检查网络和设备剩余空间'
  }

  private visibleChoices(): Choice[] {
    const word = this.search.trim().toLowerCase()
    return this.rows.filter((r: Choice) => r.name.toLowerCase().includes(word))
  }

  private chooseAll(): void {
    const names = this.visibleChoices().filter((r: Choice) => !r.unavailable).map((r: Choice) => r.name)
    const remove = names.every((name: string) => this.selected.includes(name))
    this.selected = remove ? this.selected.filter((name: string) => !names.includes(name)) :
      Array.from(new Set<string>(this.selected.concat(names)))
  }

  private change(name: string, checked: boolean): void {
    if (checked && !this.selected.includes(name)) this.selected = this.selected.concat([name])
    if (!checked) this.selected = this.selected.filter((n: string) => n !== name)
  }

  private chosen(): Choice[] {
    const names = new Set<string>(this.selected)
    return this.rows.filter((r: Choice) => names.has(r.name) && !r.unavailable)
  }

  private bytes(): number {
    let total = 0
    for (const row of this.chosen()) total += row.size
    return total
  }

  private unsupported(): number {
    return this.rows.filter((r: Choice) => r.unavailable !== '').length
  }

  private confirm(): void {
    const list = this.chosen()
    const total = this.bytes()
    const skip = this.rows.length - list.length
    if (!list.length || list.length > MAX_SELECTED || total > MAX_BYTES) return
    this.getUIContext().showAlertDialog({
      title: '下载并导出 ZIP？',
      message: '将下载所选的 ' + list.length + ' 个文件，共 ' + displaySize(total) + '，保留目录结构。' +
        (skip ? '未选中或不支持的 ' + skip + ' 项不会导出。' : '') +
        '下载完毕后请选择保存位置，期间请保持应用在前台。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '开始下载', action: () => this.exportSelected(list, total) }
    })
  }

  private async exportSelected(list: Choice[], total: number): Promise<void> {
    const job = this.job
    if (!job || this.stage !== 'choose') return
    const host = this.getUIContext().getHostContext() as common.UIAbilityContext
    const path = host.cacheDir + '/repo-' + util.generateRandomUUID(true) + '.zip'
    this.stage = 'write'
    this.error = ''
    this.progress = 0
    this.status = '正在建立 ZIP 文件'
    try {
      await job.archive(path, list, (count: number, size: number, name: string) => {
        if (job !== this.job) return
        this.current = name
        this.status = count + ' / ' + list.length + ' 个文件  ' + displaySize(size) + ' / ' + displaySize(total)
        this.progress = total > 0 ? Math.min(size / total, 1) * 100 : count / list.length * 100
      })
      if (job !== this.job || job.cancelled) return
      this.stage = 'save'
      this.status = '选择保存位置'
      this.current = ''
      const opts = new picker.DocumentSaveOptions()
      opts.newFileNames = [job.label + '-' + this.revision + '.zip']
      const uris = await new picker.DocumentViewPicker(host).save(opts)
      if (job !== this.job || job.cancelled) return
      if (!uris.length) throw new Error('没有选择保存位置')
      this.status = '正在保存 ZIP'
      const target = await fs.open(uris[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      try {
        await fs.copyFile(path, target.fd)
      } finally {
        await fs.close(target.fd)
      }
      if (job !== this.job) return
      this.stage = 'done'
      this.status = '已导出 ' + list.length + ' 个文件，保留子目录结构'
    } catch (e) {
      if (job !== this.job) return
      this.error = (this.current ? this.current + '  ' : '') + this.describe(e as Error)
      this.status = ''
      this.stage = 'choose'
    } finally {
      try {
        if (fs.accessSync(path)) await fs.unlink(path)
      } catch (_) {
        if (job === this.job) this.error = '临时 ZIP 未能清理，请在系统中清理应用缓存'
      }
    }
  }

  @Builder
  private pickRow(item: Choice) {
    Row({ space: 10 }) {
      Checkbox({ name: item.name })
        .width(19).height(19).selectedColor('#0A59F7')
        .enabled(!item.unavailable)
        .select(this.selected.includes(item.name))
        .onChange((checked: boolean) => {
          if (!item.unavailable) this.change(item.name, checked)
        })
      Column({ space: 5 }) {
        Text(item.name).fontColor($r('app.color.ink')).fontSize(14).wordBreak(WordBreak.BREAK_ALL)
        Text(item.unavailable ? item.unavailable : displaySize(item.size))
          .fontSize(12).fontColor(item.unavailable ? $r('app.color.warning') : $r('app.color.muted'))
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%').padding({ top: 9, bottom: 9 })
  }

  @Builder
  private sheet() {
    Column({ space: 12 }) {
      Row() {
        Text('导出目录').fontSize(21).fontColor($r('app.color.ink')).fontWeight(FontWeight.Bold)
        Blank()
        if (this.stage !== 'save') {
          Button(this.stage === 'write' || this.stage === 'read' ? '取消' : '关闭').attributeModifier(pressLight)
            .height(34).backgroundColor($r('app.color.soft')).fontColor($r('app.color.link')).fontSize(14)
            .onClick(() => this.dismiss())
        }
      }.width('100%')
      if (this.title) {
        Text(this.title + '  /  ' + this.revision).fontColor($r('app.color.muted')).fontSize(13)
      }
      if (this.error) {
        Text(this.error).fontColor($r('app.color.warning')).fontSize(13).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      if (this.stage === 'choose') {
        Row({ space: 8 }) {
          TextInput({ text: this.search, placeholder: '筛选文件路径' }).layoutWeight(1)
            .fontColor($r('app.color.ink')).fontSize(14).backgroundColor($r('app.color.start_window_background'))
            .onChange((v: string) => this.search = v)
          Button('切换全选').attributeModifier(pressLight).fontSize(13).height(34).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
            .onClick(() => this.chooseAll())
        }.width('100%')
        if (this.unsupported() > 0) {
          Text('有 ' + this.unsupported() + ' 项无法导出，请查看列表中的原因。')
            .fontColor($r('app.color.warning')).fontSize(13)
        }
        List() {
          ForEach(this.visibleChoices(), (file: Choice) => {
            ListItem() { this.pickRow(file) }
          }, (file: Choice) => file.name)
        }.width('100%').layoutWeight(1).divider({ strokeWidth: 1, color: $r('app.color.track') })
        Text('已选 ' + this.selected.length + ' / ' + this.rows.length + ' 项，共 ' + displaySize(this.bytes()) +
          '。每次最多 200 项、256 MB。').fontSize(13).fontColor($r('app.color.muted'))
        Button('下载并导出 ZIP').attributeModifier(pressLight).backgroundColor('#0A59F7').width('100%')
          .enabled(this.selected.length > 0 && this.selected.length <= MAX_SELECTED && this.bytes() <= MAX_BYTES)
          .onClick(() => this.confirm())
      } else {
        if (this.status) {
          Text(this.status).fontColor($r('app.color.ink')).fontSize(16)
        }
        if (this.stage === 'write') {
          Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
            .color('#0A59F7').width('100%')
          Text(this.current).fontSize(13).fontColor($r('app.color.muted')).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        if (this.stage === 'error') {
          Button('重新读取').attributeModifier(pressLight).backgroundColor('#0A59F7').onClick(() => this.show())
        }
      }
    }.padding(20).height('100%').width('100%').alignItems(HorizontalAlign.Start).backgroundColor($r('app.color.surface'))
  }

  build() {
    Button('导出目录为 ZIP').attributeModifier(pressLight).fontColor($r('app.color.link')).fontSize(14).height(40)
      .backgroundColor($r('app.color.soft')).padding({ left: 12, right: 12 })
      .onClick(() => this.show())
      .bindSheet($$this.opened, this.sheet(), {
        height: SheetSize.LARGE,
        showClose: false,
        onDisappear: () => this.dismiss()
      })
  }
}
