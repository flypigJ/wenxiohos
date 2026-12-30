import { preferences, relationalStore } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { webview } from '@kit.ArkWeb'
import { util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { DirectoryStorage } from './DirectorySearchModel'
import { providers, Provider } from '../core/Providers'
import { accountFields, browserCookie, checkFor, cookieOwner, forgetWeb } from './AccountCookies'
import { cookieSignal, loginSites } from './drives/Session'
import { Login } from './drives/Protocol'
import { CloudMarks } from '../media/CloudMarks'
import { Link, libraryLink, validShareCode } from '../core/Links'

// The pre-multi-account browser stays separate. Selecting or removing a new
// account must never import its authorization into that browser.
const LEGACY = 'web'

interface StoredAccount {
  id: string
  label: string
  nickname?: string
  custom?: boolean
  login: Login
}

interface ReloginTarget {
  platform: string
  id: string
  valid: () => boolean
}

export interface AccountRow {
  id: string
  title: string
  nickname?: string
  custom?: boolean
  selected: boolean
  expired: boolean
}

// Only this exact, in-memory handle can resolve a copy destination. No login
// data or provider subject is carried by the picker or a queued task.
export interface CopyBinding {
  readonly platform: string
  readonly ownerId: string
  valid: () => boolean
}

// The account scope is captured here. A task's local owner ID is display
// metadata and cannot grant access to a different account's favorites.
interface SharedContent {
  rows: Object[]
}

export interface SharedShelf {
  provider: string
  owner: string
  source: string
  items: string
}

export interface FavoriteScope {
  location?: () => Promise<Link>
  valid: () => boolean
  records: (change?: (saved: string) => string) => Promise<string>
}

class Book {
  active: string = LEGACY
  webRemoved: boolean = false
  webKnown: boolean = false
  webExpired: boolean = false
  webDownload?: string
  entries: StoredAccount[] = []
}

function cloneLogin(login: Login): Login {
  return { platform: login.platform, cookie: login.cookie, client: login.client,
    subject: login.subject, device: login.device, access: login.access, verification: login.verification, quotaUser: login.quotaUser }
}

function verifiedId(value: string): string {
  return typeof value === 'string' && /^[a-zA-Z0-9_-]{1,128}$/.test(value) &&
    !/^(?:0+|-1|null|undefined|unknown|guest|anonymous|true|false)$/i.test(value) ? value : ''
}

function copyAccount(book: Book, row: StoredAccount, requireIdentity: boolean): boolean {
  const login = row.login
  if (typeof row.id !== 'string' || !row.id || row.id === LEGACY || row.id === book.webDownload || !login.access ||
    (requireIdentity && !verifiedId(login.subject))) return false
  const cookie = !!checkFor(login.platform) || ['tianyi', 'c139', 'weiyun'].includes(login.platform)
  if (login.cookie !== cookie || (cookie ? accountFields(login.platform, login.access) !== login.access :
    /[\s\x00-\x1f\x7f]/.test(login.access))) return false
  return !book.entries.some((other: StoredAccount) => other !== row && (other.id === row.id ||
    (requireIdentity && (other.login.subject === login.subject || other.login.access === login.access))))
}

function supported(id: string): boolean {
  return providers.some((p: Provider) => p.id === id)
}

function decode(id: string, data: string): Book {
  const book = JSON.parse(data) as Book
  if (!book || !Array.isArray(book.entries) || book.entries.some((a: StoredAccount) =>
    !a || !a.id || typeof a.label !== 'string' || !a.login || a.login.platform !== id ||
    (a.nickname !== undefined && typeof a.nickname !== 'string') ||
    (a.custom !== undefined && typeof a.custom !== 'boolean') ||
    typeof a.login.access !== 'string' || typeof a.login.cookie !== 'boolean') ||
    (book.active === LEGACY && book.webRemoved)) throw new Error('本机账号信息不可用')
  return book
}

function nicknameOf(name: string, platform: string): string {
  const display = name.trim().replace(/[\x00-\x1f\x7f]/g, '').slice(0, 60)
  const p = providers.find((v: Provider) => v.id === platform)
  if (!display || display.replace(/\s/g, '') === p?.label.replace(/\s/g, '')) return ''
  return display
}

function availableLabel(book: Book, id: string, base: string): string {
  let label = base
  let count = 1
  while (book.entries.some((item: StoredAccount) => item.id !== id && item.label === label)) {
    label = base + ' (' + (++count) + ')'
  }
  return label
}

export class AccountStore {
  private static db?: relationalStore.RdbStore
  private static books: Map<string, Book> = new Map()
  private static queue: Promise<void> = Promise.resolve()
  private static request: number = 0
  private static prepared: boolean = false
  private static page: number = 0
  private static relogin?: ReloginTarget
  private static candidate?: Login
  private static candidateBook?: Book
  private static issued: WeakMap<Login, () => boolean> = new WeakMap()
  private static copies: WeakMap<CopyBinding, (source: boolean) => StoredAccount | undefined> = new WeakMap()
  private static copyIssued: WeakMap<Login, CopyBinding> = new WeakMap()
  private static generations: Map<string, number> = new Map()
  private static revoked?: (platform: string, localId: string) => void

  static async init(context: common.UIAbilityContext): Promise<void> {
    if (AccountStore.db) return
    const config: relationalStore.StoreConfig = {
      name: 'wenxi_accounts.db', encrypt: true, securityLevel: relationalStore.SecurityLevel.S4, allowRebuild: false
    }
    const db = await relationalStore.getRdbStore(context, config)
    await db.executeSql('CREATE TABLE IF NOT EXISTS sessions (provider TEXT PRIMARY KEY, state TEXT NOT NULL)')
    await db.executeSql('CREATE TABLE IF NOT EXISTS file_favorites (provider TEXT NOT NULL, owner TEXT NOT NULL, ' +
      'items TEXT NOT NULL, PRIMARY KEY(provider, owner))')
    await db.executeSql('CREATE TABLE IF NOT EXISTS directory_history (provider TEXT NOT NULL, owner TEXT NOT NULL, ' +
      'scope TEXT NOT NULL, revision TEXT NOT NULL, items TEXT NOT NULL, PRIMARY KEY(provider,owner,scope))')
    await db.executeSql('CREATE TABLE IF NOT EXISTS shared_favorites (provider TEXT NOT NULL, owner TEXT NOT NULL, ' +
      'source TEXT NOT NULL, address TEXT NOT NULL, code TEXT NOT NULL, items TEXT NOT NULL, changed INTEGER NOT NULL, ' +
      'PRIMARY KEY(provider,owner,source))')
    const old = preferences.getPreferencesSync(context, { name: 'wenxi_library' })
    const books: Map<string, Book> = new Map()
    for (const p of providers) {
      const item = new Book()
      item.webKnown = old.getSync('signedIn.' + p.id, false) === true
      books.set(p.id, item)
    }
    const rows = await db.querySql('SELECT provider, state FROM sessions')
    try {
      while (rows.goToNextRow()) {
        const id = rows.getString(0)
        if (supported(id)) books.set(id, decode(id, rows.getString(1)))
      }
    } finally { rows.close() }
    await CloudMarks.attach(db, (operation: () => Promise<void>): void => {
      AccountStore.queue = AccountStore.queue.then(operation).catch(() => {})
    })
    AccountStore.books = books
    AccountStore.db = db
  }

  private static book(id: string): Book {
    const value = AccountStore.books.get(id)
    if (!value || !AccountStore.db) throw new Error('请解锁设备后重试')
    return value
  }

  // Transfer records may reference this opaque local ID, never a service
  // subject, access token, browser session or the user's profile details.
  static ownerId(platform: string): string {
    const book = AccountStore.books.get(platform)
    if (!book || !AccountStore.db || book.active === LEGACY) return ''
    return book.entries.find((row: StoredAccount) => row.id === book.active && !!row.login.access)?.id ?? ''
  }

  // The original web profile is a single revocable session. It can own
  // downloads but cannot identify a person for favorites or cross-drive copies.
  static downloadId(platform: string): string {
    if (AccountStore.legacy(platform)) return AccountStore.books.get(platform)?.webDownload ?? ''
    return AccountStore.ownerId(platform)
  }

  static async downloadOwner(platform: string): Promise<string> {
    const existing = AccountStore.downloadId(platform)
    if (existing) return existing
    const current = AccountStore.watching(platform)
    if (!AccountStore.legacy(platform)) throw new Error('请先登录网盘')
    await AccountStore.edit(platform, (next: Book) => {
      if (!next.webDownload) next.webDownload = util.generateRandomUUID(true)
    }, current, '', true)
    const owner = AccountStore.downloadId(platform)
    if (!current() || !owner) throw new Error('登录状态已变更，请重新打开')
    return owner
  }

  static ownerTitle(platform: string, localId: string): string {
    if (!AccountStore.db || !localId || localId === LEGACY) return ''
    const book = AccountStore.books.get(platform)
    if (book?.webDownload === localId) return '原网页登录账号'
    return book?.entries.find((row: StoredAccount) => row.id === localId)?.label ?? ''
  }

  static ownerAvailable(platform: string, localId: string): boolean {
    if (!AccountStore.db || !localId || localId === LEGACY) return false
    const book = AccountStore.books.get(platform)
    if (book && book.webDownload === localId) return !book.webRemoved && !book.webExpired
    return book?.entries.some((row: StoredAccount) =>
      row.id === localId && !!row.login.access) ?? false
  }

  static copyRows(platform: string, sourcePlatform: string, share: boolean = false): AccountRow[] {
    const rows: AccountRow[] = []
    const from = AccountStore.books.get(sourcePlatform)
    const to = AccountStore.books.get(platform)
    const same = platform === sourcePlatform
    if (!AccountStore.db || !from || !to || (share && same)) return rows
    if (!share) {
      if (from.active === LEGACY) return rows
      const source = from.entries.find((row: StoredAccount) => row.id === from.active)
      if (!source || !copyAccount(from, source, same)) return rows
    }
    for (const row of to.entries) {
      const selected = row.id === to.active
      if ((same && selected) || !copyAccount(to, row, same || !selected)) continue
      rows.push({ id: row.id, title: row.label, selected, expired: false })
    }
    return rows
  }

  static bindCopy(platform: string, ownerId: string, sourcePlatform: string, share: boolean = false): CopyBinding {
    if (!AccountStore.copyRows(platform, sourcePlatform, share).some((row: AccountRow) => row.id === ownerId)) {
      throw new Error('账号已变更，请重新选择')
    }
    const sourceId = AccountStore.ownerId(sourcePlatform)
    const sourceCurrent = AccountStore.watching(sourcePlatform)
    const targetCurrent = AccountStore.watching(platform)
    // Removing an inactive row leaves the platform generation intact. Resolve
    // by local ID on every use, without holding the old encrypted row alive.
    let binding: CopyBinding
    const entry = (id: string): StoredAccount | undefined =>
      AccountStore.books.get(platform)?.entries.find((row: StoredAccount) => row.id === id && !!row.login.access)
    const valid = (): boolean => binding.platform === platform && binding.ownerId === ownerId &&
      binding.valid === valid && sourceCurrent() && targetCurrent() &&
      AccountStore.ownerId(sourcePlatform) === sourceId && !!entry(ownerId)
    binding = { platform, ownerId, valid }
    AccountStore.copies.set(binding, (source: boolean): StoredAccount | undefined => {
      if (!valid() || (source && (share || platform !== sourcePlatform))) return undefined
      return entry(source ? sourceId : ownerId)
    })
    return binding
  }

  static verifyCopy(binding: CopyBinding, subject: string, source: boolean = false): boolean {
    return !!verifiedId(subject) && AccountStore.copies.get(binding)?.(source)?.login.subject === subject
  }

  // Only an ordinary login may use the active-account check. A revoked or
  // unverified destination remains a bound login and must never fall back.
  static restoreBound(login: Login, serviceId: string): boolean | undefined {
    const binding = AccountStore.copyIssued.get(login)
    if (!binding) return undefined
    const resolve = AccountStore.copies.get(binding)
    const source = resolve?.(true)
    const target = resolve?.(false)
    const book = AccountStore.books.get(login.platform)
    return login.platform === 'pan123' && !!book && !!source && !!target && source.id !== target.id &&
      copyAccount(book, source, true) && copyAccount(book, target, true) &&
      AccountStore.valid(login, binding) && AccountStore.verifyCopy(binding, serviceId)
  }

  // Validate before using even cached directory information. Capture the
  // original guard so a replaced callback cannot authorize a pending response.
  static watchCopy(binding: CopyBinding, platform: string, cookie?: string): () => boolean {
    const login = AccountStore.copies.get(binding)?.(false)?.login
    if (!login || login.platform !== platform || cookie !== undefined && (!login.cookie || login.access !== cookie)) {
      throw new Error('登录状态已变更，请重新打开网盘')
    }
    return binding.valid
  }

  static copyLogin(binding: CopyBinding, platform: string): Login {
    const row = AccountStore.copies.get(binding)?.(false)
    if (!row || row.login.platform !== platform) throw new Error('登录状态已变更，请重新打开')
    const login = cloneLogin(row.login)
    AccountStore.copyIssued.set(login, binding)
    return login
  }

  static onRevoked(callback: (platform: string, localId: string) => void): void {
    AccountStore.revoked = callback
  }

  private static notifyRevoked(platform: string, localId: string, keepProgress: boolean = false): void {
    // The encrypted transaction has already committed. A listener failure
    // must not report a successful sign-out as a failed database operation.
    // Expiration invalidates the current generation. Only a new login
    // verified as the same owner may recover their existing positions.
    if (!keepProgress) CloudMarks.revoke(platform, localId)
    try { AccountStore.revoked?.(platform, localId) } catch {}
  }

  private static shareOwner(platform: string): string {
    if (!AccountStore.db || !AccountStore.books.has(platform) || AccountStore.expired(platform)) return ''
    return AccountStore.ownerId(platform) || (AccountStore.knownWeb(platform) ? '' : 'guest')
  }

  static async sharedShelves(): Promise<SharedShelf[]> {
    await AccountStore.queue
    const db = AccountStore.db
    if (!db) throw new Error('请解锁设备后重试')
    const scopes = new Map<string, () => boolean>()
    for (const p of providers) scopes.set(p.id, AccountStore.watching(p.id))
    const rows = await db.querySql('SELECT provider,owner,source,items FROM shared_favorites ORDER BY changed DESC')
    const shelves: SharedShelf[] = []
    try {
      while (rows.goToNextRow()) {
        const provider = rows.getString(0)
        const owner = rows.getString(1)
        if (owner && owner === AccountStore.shareOwner(provider) && scopes.get(provider)?.()) {
          shelves.push({ provider, owner, source: rows.getString(2), items: rows.getString(3) })
        }
      }
    } finally { rows.close() }
    return shelves
  }

  // Public addresses and codes live in the encrypted account database.
  // No web profile, temporary URL, file grant or playback ticket is saved.
  static sharedScope(platform: string, key: string, link?: Link, expected: string = ''): FavoriteScope | undefined {
    const owner = AccountStore.shareOwner(platform)
    if (!owner || (expected && expected !== owner) || !/^[0-9a-f]{64}$/.test(key)) return undefined
    const entry = link ? libraryLink(link) : undefined
    if (link && (!entry || entry.platform !== platform || entry.code && !validShareCode(platform, entry.code))) return undefined
    const watching = AccountStore.watching(platform)
    const valid = (): boolean => watching() && AccountStore.shareOwner(platform) === owner
    const keys: string[] = [platform, owner, key]
    const condition = 'WHERE provider=? AND owner=? AND source=?'
    const changed = '收藏已变化，请重新打开'
    const location = async (): Promise<Link> => {
      await AccountStore.queue
      const db = AccountStore.db
      const provider = providers.find((p: Provider) => p.id === platform)
      if (!valid() || !db || !provider) throw new Error(changed)
      const rows = await db.querySql('SELECT address,code FROM shared_favorites ' + condition, keys)
      try {
        if (!valid() || !rows.goToNextRow()) throw new Error(changed)
        const code = rows.getString(1)
        const result = libraryLink({ platform, url: rows.getString(0), code, label: provider.label, name: provider.label })
        if (!result || code && !validShareCode(platform, code)) throw new Error(changed)
        return result
      } finally { rows.close() }
    }
    const records = (change?: (saved: string) => string): Promise<string> => {
      const result = AccountStore.queue.then(async (): Promise<string> => {
        const db = AccountStore.db
        if (!valid() || !db) throw new Error(changed)
        const rows = await db.querySql('SELECT items FROM shared_favorites ' + condition, keys)
        let saved = '[]'
        try { if (rows.goToNextRow()) saved = rows.getString(0) } finally { rows.close() }
        if (!valid()) throw new Error(changed)
        if (!change) return saved
        const next = change(saved)
        if (next.length > 240000) throw new Error('收藏过多，请移除部分项目')
        if (next === '[]') await db.executeSql('DELETE FROM shared_favorites ' + condition, keys)
        else if (!(JSON.parse(next) as SharedContent).rows.length) {
          // Empty local categories can be reused without retaining a public link or code.
          await db.executeSql('INSERT OR REPLACE INTO shared_favorites (provider,owner,source,address,code,items,changed) ' +
            'VALUES (?,?,?,?,?,?,?)', [platform, owner, key, '', '', next, Date.now()])
        } else if (entry) {
          await db.executeSql('INSERT OR REPLACE INTO shared_favorites (provider,owner,source,address,code,items,changed) ' +
            'VALUES (?,?,?,?,?,?,?)', [platform, owner, key, entry.url, entry.code, next, Date.now()])
        } else {
          if (saved === '[]') throw new Error(changed)
          await db.executeSql('UPDATE shared_favorites SET items=?,changed=? ' + condition,
            [next, Date.now(), platform, owner, key])
        }
        return next
      })
      AccountStore.queue = result.then(() => {}, () => {})
      return result
    }
    return { valid, records, location }
  }

  static favorites(platform: string): FavoriteScope | undefined {
    const owner = AccountStore.ownerId(platform)
    if (!owner) return undefined
    const valid = AccountStore.watching(platform)
    const records = (change?: (saved: string) => string): Promise<string> => {
      const result = AccountStore.queue.then(async (): Promise<string> => {
        const db = AccountStore.db
        if (!db || !valid()) throw new Error('登录状态已变更，请重新打开网盘')
        const rows = await db.querySql('SELECT items FROM file_favorites WHERE provider=? AND owner=?', [platform, owner])
        let saved = '[]'
        try { if (rows.goToNextRow()) saved = rows.getString(0) } finally { rows.close() }
        if (!valid()) throw new Error('登录状态已变更，请重新打开网盘')
        if (!change) return saved
        const next = change(saved)
        if (next.length > 240000) throw new Error('收藏过多，请移除部分项目')
        await db.executeSql('INSERT OR REPLACE INTO file_favorites (provider,owner,items) VALUES (?,?,?)',
          [platform, owner, next])
        return next
      })
      AccountStore.queue = result.then(() => {}, () => {})
      return result
    }
    return { valid, records }
  }

  // A row exists only after explicit opt-in. An empty array keeps that choice,
  // whereas deleting the row turns recording off even on the next launch.
  static directoryHistory(platform: string, scope: string): DirectoryStorage | undefined {
    const owner = AccountStore.ownerId(platform)
    if (!scope || !owner || !AccountStore.canRelogin(platform, owner)) return undefined
    const current = AccountStore.watching(platform)
    const valid = (): boolean => current() && AccountStore.ownerId(platform) === owner &&
      AccountStore.canRelogin(platform, owner)
    // Some directory IDs contain names or paths. Store only a fingerprint of the root.
    const digest = hash.createHash('sha256')
    digest.update(new util.TextEncoder().encodeInto(JSON.stringify([platform, owner, scope])).buffer as ArrayBuffer)
    const keys = [platform, owner, digest.digest().toLowerCase()]
    const where = 'WHERE provider=? AND owner=? AND scope=?'
    // Different finder instances may overlap while a page is closing. A stale
    // editor must not repopulate cleared terms, even after a new opt-in.
    let revision: string | undefined
    const records = (next?: string): Promise<string> => {
      const result = AccountStore.queue.then(async (): Promise<string> => {
        const db = AccountStore.db
        if (!db || !valid()) throw new Error('登录状态已变更')
        const rows = await db.querySql('SELECT revision,items FROM directory_history ' + where, keys)
        let seen = ''
        let items = ''
        try {
          if (rows.goToNextRow()) {
            seen = rows.getString(0)
            items = rows.getString(1)
          }
        } finally { rows.close() }
        if (!valid()) throw new Error('登录状态已变更')
        if (next === undefined) {
          revision = seen
          return items
        }
        if (revision !== seen || (!seen && next !== '[]')) throw new Error('搜索记录已变更')
        if (!next) {
          await db.executeSql('DELETE FROM directory_history ' + where, keys)
          revision = ''
        } else {
          if (next.length > 10000) throw new Error('记录过长')
          const stamp = util.generateRandomUUID(true)
          await db.executeSql('INSERT OR REPLACE INTO directory_history (provider,owner,scope,revision,items) VALUES (?,?,?,?,?)',
            keys.concat([stamp, next]))
          revision = stamp
        }
        return next
      })
      AccountStore.queue = result.then(() => {}, () => {})
      return result
    }
    return { valid, records }
  }

  // Forget credentials and their private file locations in one transaction.
  private static async signOut(db: relationalStore.RdbStore, sql: string, values: string[],
    platform: string = '', owner: string = ''): Promise<void> {
    const tx = await db.createTransaction()
    try {
      await tx.execute(sql, values)
      if (owner) await tx.execute('DELETE FROM file_favorites WHERE provider=? AND owner=?', [platform, owner])
      else await tx.execute('DELETE FROM file_favorites')
      if (owner) await tx.execute('DELETE FROM shared_favorites WHERE provider=? AND owner=?', [platform, owner])
      else await tx.execute('DELETE FROM shared_favorites')
      if (owner) await tx.execute('DELETE FROM directory_history WHERE provider=? AND owner=?', [platform, owner])
      else await tx.execute('DELETE FROM directory_history')
      await CloudMarks.erase(tx, platform, owner)
      await tx.commit()
    } catch {
      await tx.rollback()
      throw new Error('未能安全退出账号，请重试')
    }
  }

  // One atomic encrypted row per provider. A cancelled login may not become
  // current just because a database write finished after the Web was dismissed.
  private static async edit(id: string, change: (next: Book) => void, active: () => boolean = () => true,
    forget: string = '', metadataOnly: boolean = false): Promise<void> {
    const result = AccountStore.queue.then(async () => {
      const db = AccountStore.db
      if (!db || !active()) throw new Error('登录已取消')
      const current = AccountStore.book(id)
      const saved = JSON.stringify(current)
      const next = decode(id, saved)
      change(next)
      const sql = 'INSERT OR REPLACE INTO sessions (provider,state) VALUES (?,?)'
      const encoded = JSON.stringify(next)
      if (encoded.length > 460000) throw new Error('本机账号过多，请移除不用的账号')
      if (forget) await AccountStore.signOut(db, sql, [id, encoded], id, forget)
      else await db.executeSql(sql, [id, encoded])
      if (!active()) {
        await db.executeSql(sql, [id, saved])
        throw new Error('登录已取消')
      }
      AccountStore.books.set(id, next)
      if (!metadataOnly || current.active !== next.active) AccountStore.advance(id)
    })
    AccountStore.queue = result.catch(() => {})
    await result
  }

  private static reloginSubject(platform: string, id: string): string {
    if (!id || id === LEGACY || !AccountStore.db) return ''
    const book = AccountStore.books.get(platform)
    if (!book || book.webDownload === id) return ''
    const match = book.entries.filter((entry: StoredAccount) => entry.id === id)
    if (match.length !== 1) return ''
    const subject = verifiedId(match[0].login.subject)
    return subject && !book.entries.some((entry: StoredAccount) =>
      entry.id !== id && entry.login.subject === subject) ? subject : ''
  }

  static canRelogin(platform: string, id: string): boolean {
    return !!AccountStore.reloginSubject(platform, id)
  }

  // A single automatic visit may span exactly our expiry and the subsequent
  // isolated login. Any further login page, switch (even A -> B -> A), logout
  // or different server-confirmed identity invalidates this one-shot proof.
  static async expireForFavorite(platform: string, owner: string): Promise<(() => boolean) | undefined> {
    if (!owner || owner !== AccountStore.ownerId(platform)) return undefined
    const subject = AccountStore.reloginSubject(platform, owner)
    const books = AccountStore.books
    const page = AccountStore.page
    const expiredGeneration = (AccountStore.generations.get(platform) ?? 0) + 1
    await AccountStore.expire(platform)
    if (!subject || AccountStore.prepared || AccountStore.page !== page || books !== AccountStore.books ||
      books.get(platform)?.active !== owner || !AccountStore.expired(platform) ||
      AccountStore.generations.get(platform) !== expiredGeneration) return undefined
    let consumed = false
    return (): boolean => {
      if (consumed) return false
      consumed = true
      // prepareLogin starts one new page. Only accept can give the expired
      // row another session, and it requires a verified subject to reclaim it.
      return AccountStore.prepared && !AccountStore.relogin && AccountStore.page === page + 1 &&
        AccountStore.books === books && AccountStore.generations.get(platform) === expiredGeneration + 1 &&
        AccountStore.ownerId(platform) === owner && AccountStore.reloginSubject(platform, owner) === subject
    }
  }

  static async prepareLogin(platform: string = '', id: string = ''): Promise<void> {
    AccountStore.finishLogin()
    if (!AccountStore.db) throw new Error('请解锁设备后重试')
    // Do not select the target, expire the old account, or revoke in-flight
    // transfers while the isolated login page is open.
    if (id) {
      const subject = AccountStore.reloginSubject(platform, id)
      if (!subject) throw new Error('无法确认原账号，请单独添加账号')
      const current = AccountStore.watching(platform)
      AccountStore.relogin = { platform, id,
        valid: (): boolean => current() && AccountStore.reloginSubject(platform, id) === subject }
    }
    // Incognito is a separate, ephemeral jar. Do not alter the normal jar.
    webview.WebCookieManager.clearAllCookiesSync(true)
    webview.WebStorage.deleteAllData(true)
    AccountStore.prepared = true
  }

  static finishLogin(): void {
    AccountStore.page++
    AccountStore.request++
    AccountStore.prepared = false
    AccountStore.relogin = undefined
    AccountStore.candidate = undefined
    AccountStore.candidateBook = undefined
  }

  static watchingLogin(platform: string): () => boolean {
    const current = AccountStore.watching(platform)
    const page = AccountStore.page
    const target = AccountStore.relogin
    return (): boolean => AccountStore.prepared && AccountStore.page === page && current() &&
      (!target || (target.platform === platform && target.valid()))
  }

  static begin(login: Login): number {
    const valid = AccountStore.watchingLogin(login.platform)
    if (!valid() || !login.access || !supported(login.platform) ||
      AccountStore.copyIssued.has(login)) throw new Error('登录已取消')
    // A late result from a login page must not supersede a later choice.
    AccountStore.candidateBook = AccountStore.book(login.platform)
    AccountStore.candidate = login
    return ++AccountStore.request
  }

  static end(request: number): void {
    if (request === AccountStore.request) {
      AccountStore.candidate = undefined
      AccountStore.candidateBook = undefined
      AccountStore.request++
    }
  }

  static async accept(request: number, login: Login, name: string, verifiedSubject: string): Promise<void> {
    const platform = login.platform
    const target = AccountStore.relogin
    const alive = (): boolean => AccountStore.request === request && AccountStore.candidate === login &&
      AccountStore.valid(login) && (!target || target.platform === platform && target.valid())
    await AccountStore.edit(platform, (next: Book) => {
      const auth = cloneLogin(login)
      if (auth.cookie) auth.access = accountFields(platform, auth.access)
      if (!auth.access || auth.access !== login.access) throw new Error('登录信息不匹配')
      // The profile endpoint, queried under the same authenticated directory
      // session, is authoritative. A browser hint can veto but cannot link.
      const subject = verifiedId(verifiedSubject)
      if (target) {
        if (!subject) throw new Error('暂时无法核验所选账号，请稍后重试')
        if (AccountStore.reloginSubject(platform, target.id) !== subject ||
          (auth.subject && subject !== auth.subject) ||
          next.entries.some((e: StoredAccount) => e.id !== target.id && e.login.access === auth.access)) {
          throw new Error('登录账号不符，请使用所选账号重新登录')
        }
      }
      if (subject && auth.subject && subject !== auth.subject) throw new Error('网盘账号已变更')
      // Wopan's quota route needs the login's phoneNum after a restart.
      // It cannot identify a previous local account on its own.
      if (platform === 'wopan' && auth.subject) auth.quotaUser = auth.subject
      auth.subject = subject
      const matching = next.entries.find((e: StoredAccount) => e.login.access === auth.access)
      if (matching && matching.login.subject && matching.login.subject !== subject) throw new Error('登录信息不匹配')
      const owners = next.entries.filter((e: StoredAccount) => !!subject && subject === e.login.subject)
      if (owners.length > 1) throw new Error('本机账号身份冲突')
      const known = owners[0]
      if (target && (!known || known.id !== target.id || known.login.cookie !== auth.cookie)) {
        throw new Error('登录账号不符，请使用所选账号重新登录')
      }
      const display = nicknameOf(name, platform)
      if (known) {
        // Older books cannot distinguish a nickname from a user note.
        // Keep their label until the user chooses to reset it.
        if (display) {
          if (known.custom === undefined) known.custom = known.label !== display
          known.nickname = display
          if (!known.custom) known.label = availableLabel(next, known.id, display)
        }
        known.login = auth
        next.active = known.id
      } else {
        const id = util.generateRandomUUID(true)
        const nickname = display || '账号 ' + (next.entries.length + 1)
        const label = availableLabel(next, id, nickname)
        next.entries.push({ id, label, nickname, custom: false, login: auth })
        next.active = id
      }
    }, alive)
    AccountStore.issued.set(login, AccountStore.watching(platform))
    AccountStore.end(request)
  }

  private static advance(platform: string): void {
    AccountStore.generations.set(platform, (AccountStore.generations.get(platform) ?? 0) + 1)
  }

  // Notes and removing another account replace the encrypted record without
  // invalidating an operation. A -> B -> A must still revoke the old handle.
  static watching(platform: string): () => boolean {
    const books = AccountStore.books
    const version = AccountStore.generations.get(platform)
    return (): boolean => books === AccountStore.books && books.has(platform) &&
      AccountStore.generations.get(platform) === version
  }

  static legacy(platform: string): boolean {
    const book = AccountStore.books.get(platform)
    return !!book && book.active === LEGACY && !book.webRemoved && !book.webExpired
  }

  static knownWeb(platform: string): boolean {
    return AccountStore.legacy(platform) && AccountStore.book(platform).webKnown
  }

  static active(platform: string): Login | undefined {
    const book = AccountStore.book(platform)
    const entry = book.entries.find((e: StoredAccount) => e.id === book.active)
    if (!entry?.login.access) return undefined
    const login = cloneLogin(entry.login)
    AccountStore.issued.set(login, AccountStore.watching(platform))
    return login
  }

  static expiredOwner(platform: string, owner: string): boolean {
    return !!owner && AccountStore.books.get(platform)?.active === owner &&
      AccountStore.expired(platform) && AccountStore.canRelogin(platform, owner)
  }

  static expired(platform: string): boolean {
    const book = AccountStore.books.get(platform)
    if (!book) return false
    if (book.active === LEGACY) return book.webExpired && !book.webRemoved
    return book.entries.some((e: StoredAccount) => e.id === book.active && !e.login.access)
  }

  static bindWeb(login: Login): void {
    if (AccountStore.copyIssued.has(login) || !AccountStore.legacy(login.platform)) {
      throw new Error('登录状态已变更，请重新打开')
    }
    AccountStore.issued.set(login, AccountStore.watching(login.platform))
  }

  static async confirm(login: Login): Promise<boolean> {
    if (!AccountStore.valid(login)) return false
    if (AccountStore.copyIssued.has(login) || AccountStore.candidate === login ||
      !login.cookie || !AccountStore.legacy(login.platform)) return true
    return login.access === await browserCookie(login.platform, false) && AccountStore.valid(login)
  }

  static valid(login: Login, expected?: CopyBinding): boolean {
    const binding = AccountStore.copyIssued.get(login)
    if (expected !== undefined && binding !== expected) return false
    if (binding) {
      const saved = AccountStore.copies.get(binding)?.(false)?.login
      return !!saved && saved.platform === login.platform && saved.access === login.access &&
        saved.cookie === login.cookie && saved.subject === login.subject && saved.client === login.client &&
        saved.device === login.device && saved.verification === login.verification && saved.quotaUser === login.quotaUser
    }
    if (AccountStore.candidate === login) {
      return !!AccountStore.candidateBook && AccountStore.candidateBook === AccountStore.books.get(login.platform)
    }
    return AccountStore.issued.get(login)?.() === true
  }

  static async cookie(origin: string, pinned?: string, binding?: CopyBinding): Promise<string> {
    const id = cookieOwner(origin)
    if (!id) throw new Error('网盘来源不匹配')
    if (binding !== undefined) {
      const login = AccountStore.copies.get(binding)?.(false)?.login
      if (!login?.cookie || login.platform !== id || (pinned !== undefined && login.access !== pinned)) {
        throw new Error('登录状态已变更，请重新打开')
      }
      return login.access
    }
    const pending = AccountStore.candidate
    if (pinned && pending?.platform === id && pending.cookie && pending.access === pinned) {
      if (!AccountStore.valid(pending)) throw new Error('登录状态已变更，请重新打开')
      return pinned
    }
    const current = AccountStore.watching(id)
    const stored = AccountStore.active(id)
    const value = AccountStore.legacy(id) ? await browserCookie(id, false) : stored?.cookie ? stored.access : ''
    if (!current() || (pinned && pinned !== value)) throw new Error('登录状态已变更，请重新打开')
    return value
  }

  static async list(platform: string): Promise<AccountRow[]> {
    const book = AccountStore.book(platform)
    const rows: AccountRow[] = []
    if (!book.webRemoved) {
      let present = book.webKnown || book.webExpired
      try {
        if (checkFor(platform)) present = !!await browserCookie(platform, false) || book.webExpired
        else present = (await cookieSignal(platform)) ?? present
      } catch {}
      if (present) rows.push({ id: LEGACY, title: '原网页登录账号', selected: book.active === LEGACY, expired: book.webExpired })
    }
    for (const entry of book.entries) {
      rows.push({ id: entry.id, title: entry.label, custom: entry.custom === true, nickname: entry.custom ? entry.nickname : undefined,
        selected: entry.id === book.active, expired: !entry.login.access })
    }
    return rows
  }

  static async rename(platform: string, id: string, label: string): Promise<void> {
    const name = label.trim()
    await AccountStore.edit(platform, (book: Book) => {
      const row = book.entries.find((e: StoredAccount) => e.id === id)
      if (!row || name.length > 32 || /[\x00-\x1f\x7f]/.test(name) ||
        !!name && book.entries.some((e: StoredAccount) => e.id !== id && e.label === name)) {
        throw new Error('备注重复或无效')
      }
      const base = row.nickname || '账号 ' + (book.entries.indexOf(row) + 1)
      row.custom = !!name && name !== base
      row.label = row.custom ? name : availableLabel(book, id, base)
    }, () => true, '', true)
  }

  static async select(platform: string, id: string): Promise<void> {
    await AccountStore.edit(platform, (book: Book) => {
      if (id === LEGACY ? book.webRemoved : !book.entries.some((e: StoredAccount) => e.id === id)) {
        throw new Error('账号已移除')
      }
      book.active = id
      if (id === LEGACY) book.webKnown = true
    })
  }

  static async expire(platform: string): Promise<void> {
    const current = AccountStore.book(platform)
    if (!current.active || AccountStore.expired(platform)) return
    const valid = AccountStore.watching(platform)
    await AccountStore.edit(platform, (book: Book) => {
      if (book.active === LEGACY) {
        book.webExpired = true
        book.webDownload = undefined
      }
      else {
        const entry = book.entries.find((e: StoredAccount) => e.id === book.active)
        if (entry) {
          // A subject is the only safe basis for restoring an old profile.
          // Never transfer its label, directory, or session to an unknown user.
          entry.login = { platform, cookie: entry.login.cookie, subject: entry.login.subject,
            client: '', device: '', access: '' }
        }
      }
    }, valid)
    const owner = current.active === LEGACY ? current.webDownload : current.active
    if (owner) AccountStore.notifyRevoked(platform, owner, AccountStore.canRelogin(platform, owner))
  }

  static async forget(platform: string, id: string): Promise<void> {
    let removed = false
    let webDownload = ''
    await AccountStore.edit(platform, (next: Book) => {
      if (id === LEGACY) {
        webDownload = next.webDownload ?? ''
        next.webDownload = undefined
        next.webRemoved = true
        next.webKnown = false
        next.webExpired = false
      } else {
        removed = next.entries.some((e: StoredAccount) => e.id === id)
        if (!removed) throw new Error('账号已移除')
        next.entries = next.entries.filter((e: StoredAccount) => e.id !== id)
      }
      // Do not silently switch a share operation to another signed-in account.
      if (next.active === id) next.active = ''
    }, () => true, id === LEGACY ? '' : id, true)
    if (webDownload) AccountStore.notifyRevoked(platform, webDownload)
    if (id === LEGACY) forgetWeb(platform, loginSites(platform))
    if (removed) AccountStore.notifyRevoked(platform, id)
  }

  static async clear(): Promise<void> {
    AccountStore.finishLogin()
    const result = AccountStore.queue.then(async () => {
      const db = AccountStore.db
      if (!db) throw new Error('请解锁设备后重试')
      // Persist an explicit sign-out for every provider. If ArkWeb fails to
      // clear a cookie, a later app launch still cannot silently use it.
      const empty = new Book()
      empty.active = ''
      empty.webRemoved = true
      const value = JSON.stringify(empty)
      const args: string[] = []
      const rows: string[] = []
      AccountStore.books.forEach((_old: Book, id: string) => {
        args.push(id, value)
        rows.push('(?,?)')
      })
      await AccountStore.signOut(db, 'INSERT OR REPLACE INTO sessions (provider,state) VALUES ' + rows.join(','), args)
      AccountStore.books.forEach((_old: Book, id: string) => {
        AccountStore.books.set(id, decode(id, value))
        AccountStore.advance(id)
      })
      AccountStore.notifyRevoked('', '')
    })
    AccountStore.queue = result.catch(() => {})
    await result
  }
}

export async function accountCookie(origin: string, pinned?: string, binding?: CopyBinding): Promise<string> {
  return AccountStore.cookie(origin, pinned, binding)
}
