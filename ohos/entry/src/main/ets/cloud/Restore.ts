import { shareRestore } from './Capabilities'
import { DriveFile } from './Files'
import { RestoreRequest } from './drives/Protocol'

interface RestoreSource {
  prepareRestore(selected: DriveFile[], path: DriveFile[], current: () => boolean): Promise<RestoreRequest>
}

interface RestoreDestination {
  list(parent: string): Promise<DriveFile[]>
  restore(request: RestoreRequest, destination: string): Promise<string[]>
  verifyDestination(parent: string, destinationId: string): Promise<void>
}

const uncertainRestore = '转存结果未确认，请先刷新目标目录核对，勿重复提交'

function normalizedName(item: DriveFile): string {
  return item.name.normalize('NFC').toLowerCase()
}

function selectedNames(items: DriveFile[]): Set<string> {
  if (!items.length || items.length > 100) throw new Error('请选择 1 至 100 个项目')
  const names = new Set<string>()
  const ids = new Set<string>()
  for (const item of items) {
    if (item.restoreBlocked || item.space || item.readOnly) throw new Error('所选项目不允许转存')
    const name = normalizedName(item)
    const key = (item.folder ? 'd:' : 'f:') + item.id
    if (!item.id || !name.trim() || name === '.' || name === '..' || /[\/\\\x00-\x1f\x7f]/.test(name) ||
      names.has(name) || ids.has(key)) throw new Error('请检查所选项目是否重名或重复')
    names.add(name)
    ids.add(key)
  }
  return names
}

// A submitted task can still be pending or partially successful. Poll only
// read operations and require a unique matching row for every source.
function completeRestore(platform: string, items: DriveFile[], ids: string[], rows: DriveFile[]): boolean {
  const byName = new Map<string, DriveFile[]>()
  for (const row of rows) {
    const key = normalizedName(row)
    const group = byName.get(key)
    if (group) group.push(row)
    else byName.set(key, [row])
  }
  const seen = new Set<string>()
  let missing = false
  for (let i = 0; i < items.length; i++) {
    const item = items[i]
    const matches = byName.get(normalizedName(item))
    if (!matches?.length) {
      missing = true
      continue
    }
    const file = matches[0]
    const id = platform === 'baidu' ? file.grant ?? '' : file.id
    if (!id || file.space || file.readOnly || seen.has(id) || matches.length !== 1 || file.name !== item.name ||
      file.folder !== item.folder || (ids[i] && id !== ids[i]) ||
      (!item.folder && item.exactBytes !== false && item.bytes > 0 &&
        (file.exactBytes === false || file.bytes !== item.bytes))) throw new Error(uncertainRestore)
    seen.add(id)
  }
  return !missing
}

// A single instance belongs to one confirmation in the destination sheet.
// A failed or timed-out write is never retried by this operation.
export class ShareRestore {
  private started: boolean = false
  submitted: boolean = false

  async run(platform: string, source: RestoreSource, drive: RestoreDestination, selected: DriveFile[],
    path: DriveFile[], parent: string, folder: DriveFile | undefined, current: () => boolean): Promise<void> {
    if (this.started || !shareRestore(platform)) throw new Error('请重新打开分享')
    this.started = true
    const check = (): void => {
      if (!current()) throw new Error(this.submitted ? uncertainRestore : '账号已变更，请重新选择')
    }
    check()
    if (!parent || (folder ? !folder.folder || folder.id !== parent || folder.readOnly : parent !== '0')) {
      throw new Error('请重新选择目标文件夹')
    }
    const destinationId = platform === 'baidu' ? folder?.grant ?? '' : ''
    const names = selectedNames(selected)
    const request = await source.prepareRestore(selected, path, current)
    check()
    if (request.platform !== platform || !request.shareId || request.items.length !== selected.length ||
      request.items.some((row: DriveFile, i: number) => row.name !== selected[i].name || row.folder !== selected[i].folder ||
        row.bytes !== selected[i].bytes)) throw new Error('分享内容已变化，请刷新后重新选择')
    selectedNames(request.items)
    const before = await drive.list(parent)
    check()
    if (before.some((file: DriveFile) => file.space)) throw new Error('请选择可写入的个人空间')
    if (before.some((file: DriveFile) => names.has(normalizedName(file)))) throw new Error('目标目录已有同名项目')
    if (platform === 'baidu') {
      request.destinationId = destinationId
      await drive.verifyDestination(parent, destinationId)
      check()
    }
    this.submitted = true
    const ids = await drive.restore(request, parent)
    check()
    if (ids.length && ids.length !== request.items.length) throw new Error(uncertainRestore)
    for (let trial = 0; trial < 4; trial++) {
      if (trial) await new Promise<void>((resolve) => setTimeout(resolve, 650))
      check()
      const rows = await drive.list(parent)
      check()
      if (platform === 'baidu') {
        await drive.verifyDestination(parent, destinationId)
        check()
      }
      if (completeRestore(platform, request.items, ids, rows)) return
    }
    throw new Error(uncertainRestore)
  }
}
