import { shareRestore } from './Capabilities'
import { DriveFile } from './Files'
import { DirectoryGroup } from './DirectorySearchModel'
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

function typedId(item: DriveFile): string {
  return (item.folder ? 'd:' : 'f:') + item.id
}

function selectedNames(items: DriveFile[]): Set<string> {
  if (!items.length || items.length > 100) throw new Error('请选择 1 至 100 个项目')
  const names = new Set<string>()
  const ids = new Set<string>()
  for (const item of items) {
    if (item.restoreBlocked || item.space || item.readOnly) throw new Error('所选项目不允许转存')
    const name = normalizedName(item)
    const key = typedId(item)
    if (!item.id || !name.trim() || name === '.' || name === '..' || /[\/\\\x00-\x1f\x7f]/.test(name) ||
      names.has(name) || ids.has(key)) throw new Error('请检查所选项目是否重名或重复')
    names.add(name)
    ids.add(key)
  }
  return names
}

// A search can return equal provider IDs under different parents. Validate
// IDs inside each source directory and names across the single destination.
export function restoreFiles(groups: DirectoryGroup[]): DriveFile[] {
  const files: DriveFile[] = []
  const names = new Set<string>()
  if (!groups.length) throw new Error('请选择要转存的项目')
  for (const group of groups) {
    if (group.path.length > 64 || group.path.some((folder: DriveFile) =>
      !folder.folder || !folder.id || folder.restoreBlocked || folder.readOnly || folder.space)) {
      throw new Error('所选目录不允许转存')
    }
    if (files.length + group.files.length > 100) throw new Error('每次最多选择 100 项')
    for (const name of selectedNames(group.files)) {
      if (names.has(name)) throw new Error('所选项目有重名，请分开转存')
      names.add(name)
    }
    files.push(...group.files)
  }
  return files
}

// A submitted task can still be pending or partially successful. Poll only
// read operations and require a unique matching row for every source.
export function completeRestore(platform: string, items: DriveFile[], ids: string[], rows: DriveFile[],
  previous?: Set<string>): boolean {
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
    const key = platform === 'pan123' ? typedId(file) : id
    if (!id || file.space || file.readOnly || seen.has(key) || previous?.has(key) || matches.length !== 1 ||
      file.name !== item.name || (platform === 'pan123' && item.md5 && file.md5 && item.md5 !== file.md5) ||
      file.folder !== item.folder || (ids[i] && id !== ids[i]) ||
      (!item.folder && item.exactBytes !== false && item.bytes > 0 &&
        (file.exactBytes === false || file.bytes !== item.bytes))) throw new Error(uncertainRestore)
    seen.add(key)
  }
  return !missing
}

// A fast-transfer preview is a single package, not a manifest. Only the
// returned destination IDs can identify its complete (possibly larger) set.
function fastPackage(request: RestoreRequest, selected: DriveFile[], path: DriveFile[]): boolean {
  const prefix = 'aliyun-fast-transfer:'
  const fast = request.aliyunFast === true
  if (!fast && !(request.platform === 'aliyun' && selected.concat(request.items)
    .some((row: DriveFile) => row.id.startsWith(prefix)))) return false
  const id = prefix + request.shareId
  if (!fast || request.platform !== 'aliyun' || !/^[a-z0-9]+$/i.test(request.shareId) || request.token ||
    request.parent || request.code || request.ancestors.length || path.length || selected.length !== 1 ||
    selected.concat(request.items).some((row: DriveFile) => row.id !== id || row.folder || !row.downloadBlocked ||
      row.download || row.bytes !== 0)) throw new Error('请重新打开阿里快传链接')
  return true
}

function packageIds(ids: string[], before: DriveFile[], parent: string): Set<string> {
  const required = new Set<string>(ids)
  const drive = parent === '0' ? ids[0]?.split(':')[0] : parent.split(':')[0]
  if (!drive || !ids.length || ids.length !== required.size || ids.length > 20000 ||
    ids.some((id: string) => !/^[a-z0-9_-]{1,128}:[a-z0-9_-]{1,160}$/i.test(id) ||
      !id.startsWith(drive + ':') || id === parent || id === drive + ':root') ||
    before.some((row: DriveFile) => required.has(row.id))) throw new Error(uncertainRestore)
  return required
}

function packageComplete(required: Set<string>, rows: DriveFile[]): boolean {
  const seen = new Set<string>()
  for (const row of rows) {
    if (!required.has(row.id)) continue
    if (row.space || row.readOnly || !row.name.trim() || seen.has(row.id) ||
      (row.spaceId && !row.id.startsWith(row.spaceId.split(':')[0] + ':'))) throw new Error(uncertainRestore)
    seen.add(row.id)
  }
  return seen.size === required.size
}

// A single instance belongs to one confirmation in the destination sheet.
// A failed or timed-out write is never retried by this operation.
export class ShareRestore {
  private started: boolean = false
  submitted: boolean = false
  confirmedRows?: DriveFile[]
  private saved: number = 0
  private uncertain: number = 0

  report(total: number): string {
    const waiting = total - this.saved - this.uncertain
    const parts: string[] = []
    if (this.saved) parts.push('已转存 ' + this.saved + ' 项')
    if (this.uncertain) parts.push(this.uncertain + ' 项待核对')
    if (waiting > 0) parts.push(waiting + ' 项未提交')
    return parts.join('，')
  }

  async runGroups(platform: string, source: () => RestoreSource, drive: RestoreDestination,
    groups: DirectoryGroup[], parent: string, folder: DriveFile | undefined, current: () => boolean): Promise<void> {
    if (this.started || !shareRestore(platform) || groups.length < 2 || !current()) throw new Error('请重新打开分享')
    this.started = true
    if (!parent || (folder ? !folder.folder || folder.id !== parent || folder.readOnly : parent !== '0')) {
      throw new Error('请重新选择目标文件夹')
    }
    const files = restoreFiles(groups)
    // Check even the last group's names before we issue the first write.
    // Each run also rechecks the live destination immediately before saving.
    const names = new Set<string>(files.map(normalizedName))
    const entries = await drive.list(parent)
    if (!current()) throw new Error('账号已变更，请重新选择')
    if (entries.some((item: DriveFile) => names.has(normalizedName(item)))) throw new Error('目标目录已有同名项目')
    for (const group of groups) {
      if (!current()) throw new Error('账号已变更，请重新选择')
      const task = new ShareRestore()
      try {
        await task.run(platform, source(), drive, group.files, group.path, parent, folder, current)
      } finally {
        if (task.submitted) {
          this.submitted = true
          this.uncertain = group.files.length
        }
      }
      this.saved += group.files.length
      this.uncertain = 0
    }
  }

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
      request.items.some((row: DriveFile, i: number) => (platform === 'pan123' && row.id !== selected[i].id) ||
        row.name !== selected[i].name || row.folder !== selected[i].folder ||
        row.bytes !== selected[i].bytes)) throw new Error('分享内容已变化，请刷新后重新选择')
    selectedNames(request.items)
    const fast = fastPackage(request, selected, path)
    const before = await drive.list(parent)
    check()
    if (before.some((file: DriveFile) => file.space)) throw new Error('请选择可写入的个人空间')
    if (!fast && before.some((file: DriveFile) => names.has(normalizedName(file)))) throw new Error('目标目录已有同名项目')
    const previous = platform === 'pan123' ? new Set<string>(before.map(typedId)) : undefined
    if (platform === 'baidu') {
      request.destinationId = destinationId
      await drive.verifyDestination(parent, destinationId)
      check()
    }
    this.submitted = true
    const ids = await drive.restore(request, parent)
    check()
    const required = fast ? packageIds(ids, before, parent) : undefined
    if (!fast && ids.length && ids.length !== request.items.length) throw new Error(uncertainRestore)
    for (let trial = 0; trial < 4; trial++) {
      if (trial) await new Promise<void>((resolve) => setTimeout(resolve, 650))
      check()
      const rows = await drive.list(parent)
      check()
      if (platform === 'baidu') {
        await drive.verifyDestination(parent, destinationId)
        check()
      }
      if (required) {
        if (!packageComplete(required, rows)) continue
        this.confirmedRows = rows
        return
      }
      if (completeRestore(platform, request.items, ids, rows, previous)) return
    }
    throw new Error(uncertainRestore)
  }
}
