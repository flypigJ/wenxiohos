import { AccountRow, AccountStore } from './AccountStore'
import { Presence } from './AccountGroups'

function nicknameHint(name: string): string {
  if (name.includes('@')) return /^[a-z0-9].+@/i.test(name) ? name[0] + '***' : ''
  const digits = name.replace(/\D/g, '')
  if (digits.length >= 7) return '尾号 ' + digits.slice(-4)
  return /^账号\s*\d+/.test(name) ? '' : name
}

// Only account management shows this second line. A service-supplied
// nickname never gains the visibility of an explicitly entered note.
export function profileNickname(row: AccountRow): string {
  const raw = row.nickname
  if (row.id === 'web' || row.custom !== true || typeof row.title !== 'string' || !row.title.trim() ||
    typeof raw !== 'string' || raw.length > 60 ||
    /[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]/.test(raw)) return ''
  const name = raw.normalize('NFKC').trim()
  if (!name || name === row.title.normalize('NFKC').trim() || /^(?:null|undefined|nan)$/i.test(name) ||
    /[:/\\=<>]|^bearer\s|^[a-z0-9_-]{24,}$/i.test(name)) return ''
  const hint = nicknameHint(name)
  if (hint === name && !/^[\p{L}\p{M}\p{So}0-9_. ·-]+$/u.test(name)) return ''
  return hint
}

// Service nicknames may be phone numbers or email addresses. Only a note
// explicitly set by the user belongs on a single-account home card.
export function profileName(row: AccountRow, index: number, count: number): string {
  if (row.id === 'web') return '原网页登录账号'
  if (row.custom && row.title) return row.title
  const label = '账号 ' + (index + 1)
  if (count <= 1 || !row.title) return label
  const hint = nicknameHint(row.title)
  return hint ? label + '（' + hint + '）' : label
}

export function profileCaption(rows: AccountRow[]): string {
  if (!rows.length) return ''
  const index = rows.findIndex((item: AccountRow) => item.selected)
  if (index < 0) return '已保存 ' + rows.length + ' 个账号，长按选择'
  const row = rows[index]
  const parts: string[] = []
  if (row.expired) parts.push('登录已过期')
  if (rows.length > 1 || row.custom) parts.push(profileName(row, index, rows.length))
  if (rows.length > 1) parts.push('共 ' + rows.length + ' 个账号')
  return parts.join(' · ')
}

export interface QuotaCheck {
  current: () => boolean
  single: boolean
  pending: boolean
  failed: boolean
}

// Profile reads and quota probes have separate lifetimes. Editing a note
// supersedes the account list without discarding an authenticated quota.
export class DriveOverview {
  private profiles: (id: string, rows: AccountRow[]) => void
  private phase: (id: string, value: string) => void
  private reads: Map<string, number> = new Map()
  private probes: Map<string, QuotaCheck> = new Map()
  private owners: Map<string, () => boolean> = new Map()
  private revision: number = 0

  constructor(profiles: (id: string, rows: AccountRow[]) => void, phase: (id: string, value: string) => void) {
    this.profiles = profiles
    this.phase = phase
  }

  async read(id: string): Promise<void> {
    const revision = ++this.revision
    this.reads.set(id, revision)
    const current = AccountStore.watching(id)
    let rows: AccountRow[]
    try { rows = await AccountStore.list(id) }
    catch { rows = [] }
    if (this.reads.get(id) === revision && current()) this.profiles(id, rows)
  }

  pin(id: string): void {
    this.owners.set(id, AccountStore.watching(id))
  }

  owns(id: string): boolean {
    return this.owners.get(id)?.() === true
  }

  begin(id: string, last: Presence, force: boolean, single: boolean): QuotaCheck | undefined {
    const earlier = this.probes.get(id)
    if (earlier && (earlier.single || single && earlier.pending)) return undefined
    const check: QuotaCheck = { current: AccountStore.watching(id), single, failed: false,
      pending: single || force && last === Presence.Active }
    this.probes.set(id, check)
    if (check.pending) this.phase(id, 'loading')
    return check
  }

  finish(id: string, check: QuotaCheck, next: Presence | undefined, capacity: boolean): boolean {
    if (this.probes.get(id) !== check) return false
    this.probes.delete(id)
    const expired = next === Presence.Check && AccountStore.expired(id)
    // Recording a confirmed expiry itself advances the account generation.
    if (!check.current() && !expired) {
      if (check.pending) this.phase(id, '')
      return false
    }
    if (expired || next === Presence.Off) {
      this.phase(id, '')
      if (expired || check.pending) this.read(id)
    } else if (check.failed) this.phase(id, 'failed')
    else if (capacity) this.phase(id, '')
    else if (check.pending) this.phase(id, 'unavailable')
    return true
  }

  changed(id: string): void {
    this.probes.delete(id)
    if (!this.owns(id)) this.owners.delete(id)
    this.phase(id, '')
    this.profiles(id, [])
    this.read(id)
  }

  reset(): void {
    this.probes.clear()
    this.reads.clear()
    this.owners.clear()
  }
}
