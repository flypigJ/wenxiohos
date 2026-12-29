import { picker } from '@kit.CoreFileKit'
import { DavCopy, DavAccount, DavClient, DavItem, makeAccount, parentOf } from './DavClient'

const ACCENT = '#235EDF'
const INK = '#18243D'
const MUTED = '#606D81'
const CANVAS = '#F4F6FA'

// Session credentials stay in process memory, separate from saved preferences and backups.
let accounts: DavAccount[] = []
let lastIndex = -1

function describe(bytes: number): string {
  if (bytes < 0) {
    return '文件'
  }
  const units = ['B', 'KB', 'MB', 'GB', 'TB']
  let index = 0
  while (bytes >= 1024 && index < units.length - 1) {
    bytes /= 1024
    index++
  }
  return bytes.toFixed(index === 0 ? 0 : 1) + ' ' + units[index]
}

function errorLabel(error: Error): string {
  return error.name === 'Error' && /[\u4e00-\u9fff]/.test(error.message) ?
    error.message : '操作失败，请检查网络、证书、服务器地址和访问权限'
}

@Component
export struct DavPanel {
  onClose: () => void = () => {}
  onDownload: (url: string, name: string, headers: Record<string, string>) => void = () => {}
  @State private screen: string = 'accounts'
  @State private active: number = -1
  @State private address: string = ''
  @State private user: string = ''
  @State private password: string = ''
  @State private folder: string = ''
  @State private items: DavItem[] = []
  @State private search: string = ''
  @State private error: string = ''
  @State private status: string = ''
  @State private busy: boolean = false
  @State private editing: string = ''
  @State private newName: string = ''
  @State private selected: DavItem | undefined = undefined
  @State private visibleAccounts: string[] = []
  @State private copying: boolean = false
  private copyJob?: DavCopy
  private originIndex: number = -1
  private originFolder: string = ''
  private closed: boolean = false

  aboutToAppear(): void {
    this.closed = false
    this.refreshAccounts()
    if (lastIndex >= 0 && lastIndex < accounts.length) {
      this.select(lastIndex)
    }
  }

  aboutToDisappear(): void {
    this.closed = true
    this.copyJob?.cancel()
    this.password = ''
  }

  private refreshAccounts(): void {
    this.visibleAccounts = accounts.map((account: DavAccount) =>
      (account.user || '访客') + '  ·  ' + account.base)
  }

  private showAccounts(): void {
    this.screen = 'accounts'
    this.password = ''
    this.error = ''
    this.status = ''
    this.editing = ''
    this.selected = undefined
    this.search = ''
    this.items = []
    this.refreshAccounts()
  }

  private back(): void {
    if (this.busy) {
      return
    }
    if (this.editing) {
      this.cancelEdit()
    } else if (this.screen === 'files' && this.folder !== accounts[this.active].base) {
      this.up()
    } else {
      this.onClose()
    }
  }

  private up(): void {
    this.open(parentOf(accounts[this.active].base, this.folder))
  }

  private select(index: number): void {
    if (this.busy) {
      return
    }
    this.active = index
    lastIndex = index
    this.screen = 'files'
    this.folder = accounts[index].base
    this.items = []
    this.open(this.folder)
  }

  private forget(index: number): void {
    accounts.splice(index, 1)
    lastIndex = -1
    this.active = -1
    this.refreshAccounts()
  }

  private async login(): Promise<void> {
    if (this.busy) {
      return
    }
    this.busy = true
    this.error = ''
    this.status = '正在连接…'
    try {
      const account = makeAccount(this.address, this.user.trim(), this.password)
      const rows = await new DavClient(account).list(account.base)
      if (this.closed) {
        return
      }
      const index = accounts.findIndex((item: DavAccount) => item.base === account.base && item.user === account.user)
      if (index < 0) {
        accounts.push(account)
        this.active = accounts.length - 1
      } else {
        accounts[index] = account
        this.active = index
      }
      lastIndex = this.active
      this.folder = account.base
      this.items = rows
      this.address = ''
      this.user = ''
      this.screen = 'files'
    } catch (e) {
      this.error = errorLabel(e as Error)
    } finally {
      this.password = ''
      this.busy = false
      this.status = ''
    }
  }

  private async open(path: string): Promise<void> {
    if (this.busy || this.closed) {
      return
    }
    this.busy = true
    this.status = '正在读取目录…'
    this.error = ''
    try {
      const rows = await new DavClient(accounts[this.active]).list(path)
      this.items = rows
      this.folder = path
      this.search = ''
    } catch (e) {
      this.error = errorLabel(e as Error)
    } finally {
      this.busy = false
      this.status = ''
    }
  }

  private download(item: DavItem): void {
    const auth = accounts[this.active].auth
    const headers: Record<string, string> = {}
    if (auth.length > 0) {
      headers['Authorization'] = auth
    }
    this.onDownload(item.href, item.name, headers)
  }

  private async upload(): Promise<void> {
    if (this.busy) {
      return
    }
    this.busy = true
    this.error = ''
    this.status = ''
    let completed = 0
    let failure = ''
    try {
      const host = this.getUIContext().getHostContext()
      if (!host) {
        throw new Error('无法打开文件选择器')
      }
      const view = new picker.DocumentViewPicker(host)
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 50
      const uris = await view.select(options)
      const client = new DavClient(accounts[this.active])
      for (const uri of uris) {
        if (this.closed) {
          return
        }
        const title = '上传 ' + (completed + 1).toString() + '/' + uris.length.toString()
        this.status = title
        await client.upload(this.folder, uri, (total: number, sent: number) => {
          if (total > 0 && !this.closed) {
            this.status = title + '  ' + Math.min(100, Math.floor(sent / total * 100)).toString() + '%'
          }
        })
        completed++
      }
    } catch (e) {
      failure = errorLabel(e as Error)
    } finally {
      this.busy = false
      this.status = ''
    }
    if (completed > 0) {
      await this.open(this.folder)
      this.status = '已上传 ' + completed.toString() + ' 个文件'
    }
    if (failure) {
      this.error = failure
    }
  }

  private edit(mode: string, item?: DavItem): void {
    this.originIndex = this.active
    this.originFolder = this.folder
    this.editing = mode
    this.selected = item
    this.newName = item?.name ?? ''
    this.search = ''
    this.status = ''
    this.error = ''
  }

  private cancelEdit(): void {
    this.editing = ''
    this.selected = undefined
    this.error = ''
    if (this.active !== this.originIndex || this.folder !== this.originFolder) {
      this.active = this.originIndex
      this.folder = this.originFolder
      this.items = []
      this.open(this.originFolder)
    }
  }

  private cycleAccount(): void {
    if (this.busy || accounts.length < 2) {
      return
    }
    this.active = (this.active + 1) % accounts.length
    this.folder = accounts[this.active].base
    this.items = []
    this.open(this.folder)
  }

  private async apply(): Promise<void> {
    if (this.busy) {
      return
    }
    this.busy = true
    this.error = ''
    this.status = '正在提交…'
    try {
      const client = new DavClient(accounts[this.active])
      const target = this.selected
      if (this.editing === 'new') {
        await client.mkdir(this.folder, this.newName)
      } else if (this.editing === 'copy' && target) {
        const host = this.getUIContext().getHostContext()
        if (!host) {
          throw new Error('无法获取临时目录')
        }
        const job = new DavCopy()
        this.copyJob = job
        this.copying = true
        await job.copy(accounts[this.originIndex], target, accounts[this.active], this.folder, this.newName,
          host.cacheDir, (message: string) => { this.status = message })
        lastIndex = this.active
      } else if (this.editing === 'move' && target) {
        await client.move(target, this.folder, this.newName)
      } else if (this.editing === 'delete' && target) {
        await client.remove(target)
      }
      this.editing = ''
      this.selected = undefined
    } catch (e) {
      this.error = errorLabel(e as Error)
      return
    } finally {
      this.status = ''
      this.copying = false
      this.copyJob = undefined
      this.busy = false
    }
    await this.open(this.folder)
  }

  private visibleRows(): DavItem[] {
    return this.items.filter((item: DavItem) =>
      ((this.editing !== 'move' && this.editing !== 'copy') ||
        (item.directory && (this.active !== this.originIndex || item.href !== this.selected?.href))) &&
      item.name.toLowerCase().includes(this.search.trim().toLowerCase()))
  }

  private pathLabel(): string {
    return '/' + decodeURIComponent(this.folder.substring(accounts[this.active].base.length))
  }

  @Builder
  private AccountList() {
    Scroll() {
      Column({ space: 14 }) {
        ForEach(this.visibleAccounts, (label: string, i: number) => {
          Row({ space: 12 }) {
            Text(label).fontSize(15).fontColor(INK).layoutWeight(1)
              .onClick(() => this.select(i))
            Button('移除').fontSize(14).fontColor('#B23131').backgroundColor('#FFF0F0')
              .onClick(() => this.forget(i))
          }.width('100%').padding(14).borderRadius(16).backgroundColor(Color.White)
        }, (label: string, index: number) => index.toString() + label)
        Column({ space: 12 }) {
          Text('连接服务器').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK)
          TextInput({ text: this.address, placeholder: 'https://example.com/dav/' })
            .type(InputType.Normal).onChange((s: string) => this.address = s)
          TextInput({ text: this.user, placeholder: '用户名，可留空' })
            .onChange((s: string) => this.user = s)
          TextInput({ text: this.password, placeholder: '密码或应用专用密码' })
            .type(InputType.Password).enableAutoFill(false)
            .onChange((s: string) => this.password = s)
          Text('使用 HTTPS 和 Basic 认证。账号只保留到本次应用进程结束。')
            .fontColor(MUTED).fontSize(13).lineHeight(20)
          Button('连接').width('100%').backgroundColor(ACCENT)
            .enabled(this.address.trim().length > 0)
            .onClick(() => this.login())
        }.alignItems(HorizontalAlign.Start).width('100%').padding(18).borderRadius(20).backgroundColor(Color.White)
      }.width('100%')
    }.layoutWeight(1).align(Alignment.Top)
  }

  @Builder
  private EditingBar() {
    Column({ space: 10 }) {
      if (this.editing === 'delete') {
        Text('确认删除“' + (this.selected?.name ?? '') + '”？' +
          (this.selected?.directory ? '目录内的文件也会一起删除。' : '') + '此操作可能无法撤销。')
          .fontSize(15).fontColor(INK).lineHeight(22)
      } else {
        if (this.editing === 'copy') {
          Text('目标账号  ' + (accounts[this.active].user || '访客') + '  ' + accounts[this.active].base)
            .fontSize(14).fontColor(INK).maxLines(2)
          if (accounts.length > 1) {
            Button('切换目标账号').fontSize(14).fontColor(ACCENT).backgroundColor(CANVAS)
              .onClick(() => this.cycleAccount())
          }
          Text(this.originIndex === this.active ? '服务器直接复制，不覆盖同名项目。' :
            '跨账号复制将先下载到本机缓存，再上传，完成后清理缓存。只支持 512 MB 以内的单个文件。')
            .fontSize(13).fontColor(MUTED)
        } else {
          Text(this.editing === 'new' ? '新建文件夹' : '修改名称，或浏览目录选择目标位置')
            .fontSize(14).fontColor(INK)
        }
        TextInput({ text: this.newName, placeholder: '输入名称' }).onChange((s: string) => this.newName = s)
      }
      Row({ space: 12 }) {
        Button('取消').layoutWeight(1).fontColor(INK).backgroundColor(CANVAS)
          .onClick(() => this.cancelEdit())
        Button(this.editing === 'delete' ? '确认删除' : this.editing === 'new' ? '创建' : this.editing === 'copy' ? '复制到这里' : '保存到这里')
          .backgroundColor(this.editing === 'delete' ? '#BA3535' : ACCENT)
          .layoutWeight(1)
          .enabled(this.editing === 'delete' || this.newName.trim().length > 0)
          .onClick(() => this.apply())
      }
    }.padding(14).width('100%').borderRadius(16).backgroundColor(Color.White)
  }

  @Builder
  private FileRow(item: DavItem) {
    Row({ space: 10 }) {
      Column({ space: 5 }) {
        Text(item.name).fontColor(item.directory ? ACCENT : INK).fontSize(16).fontWeight(FontWeight.Medium)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(item.directory ? '文件夹' : describe(item.size) + '  ' + item.modified)
          .fontColor(MUTED).fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        .onClick(() => {
          if (item.directory) {
            this.open(item.href)
          } else {
            this.download(item)
          }
        })
      if (this.editing !== 'move' && this.editing !== 'copy') {
        if (!item.directory) {
          Button('下载').fontColor(ACCENT).fontSize(14).backgroundColor('#ECF2FF')
            .onClick(() => this.download(item))
        }
        Button('更多').fontColor(MUTED).fontSize(14).backgroundColor(CANVAS)
          .bindMenu([
            { value: '复制或跨账号转存', action: () => this.edit('copy', item) },
            { value: '移动或重命名', action: () => this.edit('move', item) },
            { value: '删除', action: () => this.edit('delete', item) }
          ])
      }
    }.padding(14).width('100%').backgroundColor(Color.White).borderRadius(16)
  }

  @Builder
  private Directory() {
    Row({ space: 12 }) {
      Button('上一级').fontSize(14).backgroundColor(Color.White).fontColor(ACCENT)
        .enabled(this.folder !== accounts[this.active].base && (!this.editing || this.editing === 'move' || this.editing === 'copy'))
        .onClick(() => this.up())
      Text(this.pathLabel()).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%')
    if (this.editing) {
      this.EditingBar()
    } else {
      Row({ space: 8 }) {
        Button('上传文件').fontSize(14).backgroundColor(ACCENT).layoutWeight(1)
          .onClick(() => this.upload())
        Button('新建目录').fontSize(14).fontColor(ACCENT).backgroundColor(Color.White).layoutWeight(1)
          .onClick(() => this.edit('new'))
        Button('刷新').fontSize(14).fontColor(INK).backgroundColor(Color.White)
          .onClick(() => this.open(this.folder))
      }
      TextInput({ text: this.search, placeholder: '筛选当前目录' }).backgroundColor(Color.White)
        .onChange((s: string) => this.search = s)
    }
    if (!this.busy && !this.error && this.visibleRows().length === 0) {
      Text((this.editing === 'move' || this.editing === 'copy') ? '没有可选的子目录' : this.search ? '没有匹配的项目' : '目录为空')
        .fontSize(15).fontColor(MUTED).margin({ top: 30 })
    }
    List({ space: 9 }) {
      ForEach(this.visibleRows(), (item: DavItem) => {
        ListItem() {
          this.FileRow(item)
        }
      }, (item: DavItem) => item.href + ':' + item.size.toString() + ':' + item.modified + ':' + this.editing)
    }.layoutWeight(1).width('100%').enabled(!this.editing || this.editing === 'move' || this.editing === 'copy')
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Button('返回').backgroundColor(Color.White).fontSize(15).fontColor(ACCENT)
          .onClick(() => this.back())
        Column({ space: 3 }) {
          Text('WebDAV').fontSize(22).fontColor(INK).fontWeight(FontWeight.Bold)
          if (this.screen === 'files') {
            Text(accounts[this.active].user || '访客').fontColor(MUTED).fontSize(12).maxLines(1)
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        if (this.screen === 'files') {
          Button('账号').backgroundColor(Color.White).fontColor(ACCENT).fontSize(15)
            .onClick(() => this.showAccounts())
        }
      }.width('100%').enabled(!this.busy)
      if (this.status) {
        Text(this.status).fontColor(ACCENT).fontSize(14)
      }
      if (this.error) {
        Text(this.error).fontColor('#B23131').fontSize(14)
      }
      if (this.copying) {
        Button('取消复制').fontColor('#BA3535').backgroundColor(Color.White)
          .onClick(() => this.copyJob?.cancel())
      } else if (this.screen === 'accounts') {
        this.AccountList()
      } else {
        this.Directory()
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 14, bottom: 14 })
      .backgroundColor(CANVAS).enabled(!this.busy || this.copying)
  }
}
