// One sandbox journal shared by previews and the durable download queue.
// Never write provider tokens, filenames, signed URLs or share codes to it.
import { common } from '@kit.AbilityKit'
import { hash, fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { Download } from '../transfers/TransferModel'
import { Queue } from '../transfers/Queue'
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { Personal } from './Personal'
import { TemporaryBook } from './TemporaryBook'
import { DriveFile } from './Files'
import { TemporaryDirectory, TemporaryRecord, TemporaryFile, temporaryReviewPath, temporaryConflict } from './TemporaryDownload'
import { RestoreRequest } from './drives/Protocol'

function digest(text: string): string {
  const key = hash.createHash('sha256')
  key.update(new util.TextEncoder().encodeInto(text).buffer as ArrayBuffer)
  return key.digest().toLowerCase()
}

// Some providers do not have a stable profile endpoint. There the identity
// is the installation's immutable login row, never the active slot's label.
// The legacy web slot can change owners, so a fresh profile is mandatory.
export async function temporarySubject(platform: string, owner: string, drive: Personal): Promise<string> {
  if (!owner || AccountStore.downloadId(platform) !== owner) throw new Error('登录状态已变更')
  if (platform === 'baidu' || platform === 'quark' || platform === 'uc') {
    const subject = await drive.identify()
    const expected = AccountStore.active(platform)?.subject
    if (!subject || subject === '0' || (expected && expected !== subject)) throw new Error('网盘账号已变更')
    return subject
  }
  if (AccountStore.ownerId(platform) !== owner) throw new Error('请先登录网盘')
  return AccountStore.active(platform)?.subject || owner
}

function account(platform: string, owner: string, subject: string): string {
  return digest(JSON.stringify([platform, owner, subject]))
}

export interface TemporaryReview {
  id: string
  platform: string
  path: string
  ready: boolean
}

const pendingJournal = '临时转存记录未保存，将在下次保存时重试'

export class TemporaryCopies {
  private static ledger?: TemporaryBook
  private static busy: boolean = false
  private static timer: number = -1
  private static retry: Map<string, number> = new Map<string, number>()
  private static attempts: Map<string, number> = new Map<string, number>()
  private static preparing: Map<string, Promise<void>> = new Map<string, Promise<void>>()
  private static wake: number = 0

  static init(context: common.UIAbilityContext): void {
    if (TemporaryCopies.ledger) { TemporaryCopies.schedule(); return }
    const path = context.filesDir + '/transfers/temporary-copies.json'
    try {
      const entries: TemporaryRecord[] = fs.accessSync(path) ? JSON.parse(fs.readTextSync(path)) as TemporaryRecord[] : []
      const book = new TemporaryBook(entries, (rows: TemporaryRecord[]) => {
        try {
          const file = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
          try {
            const bytes = new util.TextEncoder().encodeInto(JSON.stringify(rows))
            if (fs.writeSync(file.fd, bytes.buffer as ArrayBuffer) !== bytes.byteLength) throw new Error('write')
            fs.fsyncSync(file.fd)
          } finally { fs.closeSync(file.fd) }
          fs.renameSync(path + '.tmp', path)
        } catch { throw new Error('未能保存临时转存记录，请检查剩余空间') }
      })
      TemporaryCopies.ledger = book
      Queue.observeSaved((items: Download[]) => {
        try {
          book.saved(items)
          if (Queue.cleanupWarning === pendingJournal) Queue.cleanupWarning = ''
          TemporaryCopies.schedule()
        } catch { Queue.cleanupWarning = pendingJournal }
      })
    } catch {
      Queue.cleanupWarning = '未能读取临时转存记录，已停止自动清理'
    }
  }

  private static eligible(row: TemporaryRecord): boolean {
    return !AccountStore.expired(row.platform) && AccountStore.downloadId(row.platform) === row.owner &&
      !!TemporaryCopies.ledger?.available(row)
  }

  private static visible(row: TemporaryRecord): boolean {
    return !AccountStore.expired(row.platform) && AccountStore.downloadId(row.platform) === row.owner &&
      (!row.ready || TemporaryCopies.retry.has(row.id))
  }

  static originalReceipt(item: Download, capture: boolean): string {
    const entry = TemporaryCopies.ledger?.original(item, capture)
    return entry ? digest(entry) : ''
  }

  static reviews(): TemporaryReview[] {
    const out: TemporaryReview[] = []
    for (const row of TemporaryCopies.ledger?.detached() ?? []) {
      if (TemporaryCopies.visible(row)) {
        out.push({ id: row.id, platform: row.platform, path: temporaryReviewPath(row), ready: row.ready })
      }
    }
    return out
  }

  static async locate(id: string, platform: string, drive: Personal, current: () => boolean): Promise<DriveFile[]> {
    const book = TemporaryCopies.ledger
    const row = book?.detached().find((entry: TemporaryRecord) => entry.id === id && entry.platform === platform)
    if (!book || !row || !current() || !TemporaryCopies.visible(row)) throw new Error('请重新核对临时目录')
    const valid = (): boolean => current() && book.detached().includes(row) && TemporaryCopies.visible(row)
    const subject = await temporarySubject(platform, row.owner, drive)
    if (!valid() || row.account !== account(platform, row.owner, subject)) throw new Error('账号已变更')
    return new TemporaryDirectory(row, drive, digest, valid).locate()
  }

  static recheck(id: string): boolean {
    const row = TemporaryCopies.ledger?.pending().find((entry: TemporaryRecord) => entry.id === id)
    if (!row || !TemporaryCopies.eligible(row) || !TemporaryCopies.retry.has(id) || TemporaryCopies.busy) return false
    TemporaryCopies.retry.set(id, 0)
    TemporaryCopies.attempts.delete(id)
    TemporaryCopies.schedule()
    return true
  }

  static schedule(): void {
    const book = TemporaryCopies.ledger
    if (!book || TemporaryCopies.busy) return
    const due = book.pending().filter((row: TemporaryRecord) => TemporaryCopies.eligible(row) &&
      TemporaryCopies.retry.get(row.id) !== Number.MAX_SAFE_INTEGER)
    if (!due.length) return
    let delay = 600000
    const now = Date.now()
    for (const row of due) delay = Math.min(delay, (TemporaryCopies.retry.get(row.id) ?? 0) - now)
    const target = now + Math.max(750, delay)
    if (TemporaryCopies.timer !== -1) {
      if (TemporaryCopies.wake <= target) return
      clearTimeout(TemporaryCopies.timer)
    }
    TemporaryCopies.wake = target
    TemporaryCopies.timer = setTimeout(() => {
      TemporaryCopies.timer = -1
      TemporaryCopies.sweep(book)
    }, Math.max(750, delay))
  }

  private static async sweep(book: TemporaryBook): Promise<void> {
    if (TemporaryCopies.busy) return
    TemporaryCopies.busy = true
    try {
      for (const row of book.pending()) {
        if ((TemporaryCopies.retry.get(row.id) ?? 0) > Date.now() || !TemporaryCopies.eligible(row)) continue
        const watched = AccountStore.watching(row.platform)
        const valid = (): boolean => watched() && TemporaryCopies.eligible(row)
        let drive: Personal | undefined
        try {
          drive = await DriveLogin.open(row.platform)
          if (!drive || !valid()) throw new Error('login')
          const subject = await temporarySubject(row.platform, row.owner, drive)
          if (!valid() || row.account !== account(row.platform, row.owner, subject)) throw new Error('account')
          await new TemporaryDirectory(row, drive, digest, valid).cleanup()
          if (!valid()) throw new Error('changed')
          book.forget(row)
          TemporaryCopies.retry.delete(row.id)
          TemporaryCopies.attempts.delete(row.id)
          if (!TemporaryCopies.retry.size) Queue.cleanupWarning = ''
        } catch (error) {
          const attempts = (TemporaryCopies.attempts.get(row.id) ?? 0) + 1
          TemporaryCopies.attempts.set(row.id, attempts)
          const pause = temporaryConflict(error as Error) || attempts >= 3
          if (pause) Queue.cleanupWarning = '可在传输设置中查看未清理的临时副本'
          TemporaryCopies.retry.set(row.id, pause ? Number.MAX_SAFE_INTEGER :
            Date.now() + (attempts === 1 ? 30000 : 600000))
        } finally { drive?.close() }
      }
    } finally {
      TemporaryCopies.busy = false
      TemporaryCopies.schedule()
    }
  }

  static async create(request: RestoreRequest, owner: string, subject: string, drive: Personal,
    current: () => boolean, beforeRestore?: () => void): Promise<TemporaryLease> {
    const book = TemporaryCopies.ledger
    const platform = request.platform
    if (!book) throw new Error('无法记录临时副本，请检查剩余空间')
    if (!current() || !owner || !subject || AccountStore.downloadId(platform) !== owner) throw new Error('登录状态已变更')
    const lock = platform + ':' + owner
    // Two copies from the same share can enter UploadQueue in one turn.
    // Serialize creation and the receipt only. Do not lock the stream or
    // the target upload, or mistake contention for a lost account.
    const previous = TemporaryCopies.preparing.get(lock)
    const valid = (): boolean => current() && TemporaryCopies.ledger === book &&
      AccountStore.downloadId(platform) === owner && !AccountStore.expired(platform)
    let next: () => void = () => {}
    const completed = new Promise<void>((resolve) => { next = resolve })
    const tail = previous ? previous.then(() => completed) : completed
    TemporaryCopies.preparing.set(lock, tail)
    try {
      if (previous) await TemporaryCopies.waitTurn(previous, valid)
      if (!valid()) throw new Error('登录状态已变更')
      return await TemporaryCopies.prepare(book, request, owner, subject, drive, valid, beforeRestore)
    } finally {
      next()
      tail.then(() => {
        if (TemporaryCopies.preparing.get(lock) === tail) TemporaryCopies.preparing.delete(lock)
      })
    }
  }

  private static async waitTurn(previous: Promise<void>, current: () => boolean): Promise<void> {
    let timer = -1
    try {
      await new Promise<void>((resolve, reject) => {
        timer = setInterval(() => {
          if (!current()) reject(new Error('操作已停止'))
        }, 250)
        previous.then(() => resolve())
      })
    } finally {
      if (timer !== -1) clearInterval(timer)
    }
  }

  private static async prepare(book: TemporaryBook, request: RestoreRequest, owner: string,
    subject: string, drive: Personal, current: () => boolean, beforeRestore?: () => void): Promise<TemporaryLease> {
    const platform = request.platform
    const id = util.generateRandomUUID(true).toLowerCase()
    const record: TemporaryRecord = { platform, id, owner, created: Date.now(), account: account(platform, owner, subject),
      space: '', base: '', folder: '', copy: '', ready: false }
    // The player can hand a verified copy to the download queue. Its
    // original hold may disappear while the new task is being reserved.
    let references = 0
    const borrow = (): (() => void) => {
      references++
      let active = true
      return (): void => {
        if (!active) return
        active = false
        if (--references) return
        try { book.release(id) }
        catch { Queue.cleanupWarning = pendingJournal }
        TemporaryCopies.schedule()
      }
    }
    book.hold(id)
    const primary = borrow()
    try {
      const directory = new TemporaryDirectory(record, drive, digest, current)
      const item = await directory.create(request, (entry: TemporaryRecord) => book.stage(entry), beforeRestore)
      const issue = (drop: () => void): TemporaryLease => {
        let closed = false
        const release = (): void => { closed = true; drop() }
        const retain = (): (() => void) => {
          if (closed) throw new Error('临时副本已释放')
          return borrow()
        }
        // No extra hold between episodes. Reacquire from an in-flight
        // handoff or from the matching, still-pending queue receipt.
        const available = (): boolean => closed && (references > 0 || book.canReclaim(record))
        const reopen = (): TemporaryLease | undefined => {
          if (!closed || !references && !book.reclaim(record)) return undefined
          return issue(borrow())
        }
        return { id, item, confirmed: !!record.copy, release, retain, available, reopen }
      }
      return issue(primary)
    } catch (err) {
      primary()
      throw new Error((err as Error).message)
    }
  }
}

export interface TemporaryLease {
  id: string
  confirmed: boolean
  item: TemporaryFile
  release: () => void
  retain: () => (() => void)
  available: () => boolean
  reopen: () => TemporaryLease | undefined
}
