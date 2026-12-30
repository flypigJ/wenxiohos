import { DriveLogin } from './DriveLogin'
import { DriveFile } from './Files'
import { Personal } from './Personal'
import { canCreateShare, checkShare, ShareAccess, shareText } from './ShareCapabilities'

export const BATCH_SHARE_LIMIT = 100

export interface BatchShareEntry {
  name: string
  link: string
  issue: string
}

export interface BatchShareReport {
  entries: BatchShareEntry[]
  running: boolean
  reason: string
  expired: boolean
}

export function batchShareText(report: BatchShareReport, index: number): string {
  const text: string[] = []
  for (let i = 0; i < report.entries.length; i++) {
    const row = report.entries[i]
    if (!row.link || (index !== -1 && index !== i)) continue
    const title = row.name.replace(/[\r\n\u2028\u2029]+/g, ' ')
    text.push(shareText(title, row.link))
  }
  return text.join('\n\n')
}

interface BatchSharePlan {
  platform: string
  parent: string
  files: DriveFile[]
  pass: string
  days: number
  access: ShareAccess
  changePassword: boolean
}

const changed = '文件或权限已变化，请刷新目录后重试'

function validate(plan: BatchSharePlan, web: boolean): void {
  const files = plan.files
  if (!canCreateShare(plan.platform) || files.length < 2 || files.length > BATCH_SHARE_LIMIT) throw new Error(changed)
  if (plan.changePassword) {
    if (plan.platform !== 'lanzou' || !/^[A-Za-z0-9]{2,12}$/.test(plan.pass)) throw new Error(changed)
  } else if (web && plan.pass !== '') throw new Error(changed)
  const ids = new Set<string>()
  for (const file of files) {
    if (file.readOnly || file.space || !file.id || !file.name || file.id === '0' || file.id.startsWith('@') ||
      file.spaceId !== files[0].spaceId || ids.has(file.id)) throw new Error(changed)
    if (!web) checkShare(plan.platform, [file], plan.pass, plan.days, { access: plan.access })
    ids.add(file.id)
  }
}

// Re-open this directory on the isolated adapter before writing. Some share
// endpoints take an ID only, so a folder/file collision is ambiguous here.
function verified(files: DriveFile[], rows: DriveFile[]): DriveFile[] {
  const wanted = new Set<string>(files.map((item: DriveFile) => item.id))
  const found = new Map<string, DriveFile>()
  for (const row of rows) {
    if (!wanted.has(row.id)) continue
    if (found.has(row.id)) throw new Error(changed)
    found.set(row.id, row)
  }
  return files.map((file: DriveFile): DriveFile => {
    const row = found.get(file.id)
    if (!row || row.space || row.readOnly || row.spaceId !== file.spaceId ||
      row.folder !== file.folder || row.name !== file.name || row.modified !== file.modified ||
      row.listedParent !== file.listedParent || row.listedVersion !== file.listedVersion ||
      row.contentRevision !== file.contentRevision || row.md5 !== file.md5 || row.grant !== file.grant ||
      (!file.folder && (row.bytes !== file.bytes || (file.exactBytes !== false && row.exactBytes === false)))) {
      throw new Error(changed)
    }
    return row
  })
}

export class BatchShare {
  private started: boolean = false
  private stopped: boolean = false
  private writer?: Personal
  private issuing: string = ''
  private entries: BatchShareEntry[] = []

  private report(running: boolean, reason: string = '', expired: boolean = false): BatchShareReport {
    return { entries: this.entries.slice(), running, reason, expired }
  }

  private release(): void {
    this.writer?.close()
    this.writer = undefined
  }

  stop(): BatchShareReport {
    this.stopped = true
    this.release()
    if (this.issuing) {
      this.entries.push({ name: this.issuing, link: '', issue: '结果未确认，请到网盘核对' })
      this.issuing = ''
    }
    return this.report(false, '已停止')
  }

  async run(account: Personal, plan: BatchSharePlan, current: () => boolean,
    update: (report: BatchShareReport) => void): Promise<void> {
    if (this.started || this.stopped || !current()) return
    this.started = true
    const web = plan.platform === 'ctfile' || plan.platform === 'lanzou'
    update(this.report(true))
    try {
      validate(plan, web)
      const writer = account.forkReader()
      this.writer = writer
      let files = plan.files
      if (plan.platform === 'ctfile') {
        await writer.connect(false, account.uploadSpace())
        const space = writer.uploadSpace()
        if (!space || files[0].spaceId !== space || account.uploadSpace() !== space) throw new Error(changed)
      } else if (!web) {
        files = verified(files, await writer.list(plan.parent))
      }
      // WebDisk.shareLink separately rechecks the parent, item and workspace.
      const issued = new Set<string>()
      for (const file of files) {
        if (this.stopped || !current()) return
        this.issuing = file.name
        let link = ''
        let issue = ''
        try {
          link = web ? await writer.shareLink(plan.parent, file, plan.pass, plan.changePassword) :
            await writer.shareBatch([file], plan.pass, plan.days, { access: plan.access })
          const address = link.split(' ')[0]
          if (!address || issued.has(address)) throw new Error('未确认')
          issued.add(address)
        } catch (err) {
          // Only an explicit item-level denial is safe to skip. A timeout or
          // a malformed receipt may follow a completed write. Never replay it.
          if (!/不允许分享|禁止分享|无权分享|不支持分享|分享权限不足/.test((err as Error).message ?? '')) throw err as Error
          issue = '此项不允许分享'
        }
        if (this.stopped || !current()) return
        this.issuing = ''
        this.entries.push({ name: file.name, link, issue })
        update(this.report(this.entries.length < files.length))
      }
    } catch (err) {
      if (this.stopped || !current()) return
      const expired = DriveLogin.expired(err as Error)
      let reason = '未能核对文件，请刷新目录后重试'
      if (this.issuing) {
        this.entries.push({ name: this.issuing, link: '', issue: '结果未确认，请到网盘核对' })
        this.issuing = ''
        reason = '已停止，请先核对未确认的分享'
      }
      update(this.report(false, expired ? '登录已过期，关闭后请重新登录' : reason, expired))
    } finally {
      this.release()
    }
  }
}
