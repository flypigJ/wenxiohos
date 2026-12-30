// AGPL-3.0-only. Use the encrypted account database and its write queue.
// Never use a media URL, file name, browser profile or login as an identifier.
import { relationalStore } from '@kit.ArkData'
import { CloudMark } from './MediaFormat'
import { resumeAt } from './PlaybackModel'

interface StoredMark {
  provider: string
  owner: string
  key: string
  position: number
  duration: number
}

type ScheduleMark = (operation: () => Promise<void>) => void
const LIMIT_MARKS = 256
const OWNER_ID = /^(?:[0-9a-f]{32}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/i
const PRUNE_MARKS = 'DELETE FROM cloud_marks WHERE rowid NOT IN ' +
  '(SELECT rowid FROM cloud_marks ORDER BY rowid DESC LIMIT ' + LIMIT_MARKS + ')'

function validKey(provider: string, owner: string, key: string): boolean {
  return /^[a-z0-9]{1,24}$/.test(provider) && (!owner || OWNER_ID.test(owner)) && /^[a-f0-9]{64}$/.test(key)
}

export class CloudMarks {
  private static db?: relationalStore.RdbStore
  private static schedule?: ScheduleMark
  private static records: Map<string, StoredMark> = new Map()
  private static generation: number = 0
  private static revoked: Map<string, number> = new Map()

  static async attach(db: relationalStore.RdbStore, schedule: ScheduleMark): Promise<void> {
    CloudMarks.generation++
    CloudMarks.records.clear()
    CloudMarks.revoked.clear()
    CloudMarks.schedule = undefined
    CloudMarks.db = undefined
    try {
      await db.executeSql('CREATE TABLE IF NOT EXISTS cloud_marks (provider TEXT NOT NULL, owner TEXT NOT NULL, ' +
        'fingerprint TEXT PRIMARY KEY, position INTEGER NOT NULL, duration INTEGER NOT NULL)')
      CloudMarks.db = db
      await db.executeSql(PRUNE_MARKS)
      const rows = await db.querySql('SELECT provider,owner,fingerprint,position,duration FROM cloud_marks ORDER BY rowid')
      try {
        while (rows.goToNextRow()) {
          const provider = rows.getString(0)
          const owner = rows.getString(1)
          const key = rows.getString(2)
          const position = rows.getLong(3)
          const duration = rows.getLong(4)
          if (!validKey(provider, owner, key) || !Number.isSafeInteger(duration) || !Number.isSafeInteger(position) ||
            position <= 0 || resumeAt(position, duration) !== position) continue
          CloudMarks.records.set(key, { provider, owner, key, position, duration })
        }
      } finally { rows.close() }
      CloudMarks.schedule = schedule
    } catch {
      // A failed optional cache must not prevent login or media playback.
      CloudMarks.records.clear()
    }
  }

  // The account store calls this in the same transaction as sign-out.
  static async erase(tx: relationalStore.Transaction, provider: string, owner: string): Promise<void> {
    if (!CloudMarks.db) return
    if (owner) await tx.execute('DELETE FROM cloud_marks WHERE provider=? AND owner=?', [provider, owner])
    else if (!provider) await tx.execute('DELETE FROM cloud_marks')
  }

  static revoke(provider: string, owner: string): void {
    if (!provider && !owner) {
      CloudMarks.generation++
      CloudMarks.records.clear()
      CloudMarks.revoked.clear()
      return
    }
    if (!provider || !owner) return
    const scope = provider + ':' + owner
    CloudMarks.revoked.set(scope, (CloudMarks.revoked.get(scope) ?? 0) + 1)
    CloudMarks.records.forEach((entry: StoredMark, key: string) => {
      if (entry.provider === provider && entry.owner === owner) CloudMarks.records.delete(key)
    })
    // Expiration also triggers revocation but does not remove the account.
    const db = CloudMarks.db
    if (db) CloudMarks.schedule?.(async (): Promise<void> => {
      await db.executeSql('DELETE FROM cloud_marks WHERE provider=? AND owner=?', [provider, owner])
    })
  }

  static bind(provider: string, owner: string, key: string, valid: () => boolean): CloudMark | undefined {
    const db = CloudMarks.db
    const schedule = CloudMarks.schedule
    if (!db || !schedule || !validKey(provider, owner, key)) return undefined
    const generation = CloudMarks.generation
    const scope = provider + ':' + owner
    const version = CloudMarks.revoked.get(scope)
    const active = (): boolean => {
      try {
        return generation === CloudMarks.generation && version === CloudMarks.revoked.get(scope) && valid()
      } catch { return false }
    }
    if (!active()) return undefined
    const read = (duration?: number): number => {
      if (!active()) return 0
      const entry = CloudMarks.records.get(key)
      if (!entry || entry.provider !== provider || entry.owner !== owner ||
        duration !== undefined && duration !== entry.duration) return 0
      return entry.position
    }
    const write = (value: number, duration: number): void => {
      if (!active() || !Number.isSafeInteger(duration) || duration <= 0 || !Number.isFinite(value) || value < 0) return
      const position = resumeAt(value, duration)
      const previous = CloudMarks.records.get(key)
      if (previous && (previous.owner !== owner || previous.provider !== provider)) return
      if (!position ? !previous : previous?.position === position && previous.duration === duration) return
      CloudMarks.records.delete(key)
      if (position) {
        CloudMarks.records.set(key, { provider, owner, key, position, duration })
        if (CloudMarks.records.size > LIMIT_MARKS) CloudMarks.records.delete(Array.from(CloudMarks.records.keys())[0])
      }
      schedule(async (): Promise<void> => {
        if (!active()) return
        if (!position) {
          await db.executeSql('DELETE FROM cloud_marks WHERE provider=? AND owner=? AND fingerprint=?', [provider, owner, key])
          return
        }
        await db.executeSql('INSERT OR REPLACE INTO cloud_marks (provider,owner,fingerprint,position,duration) ' +
          'VALUES (?,?,?,?,?)', [provider, owner, key, position, duration])
        await db.executeSql(PRUNE_MARKS)
      })
    }
    return { read, write }
  }
}
