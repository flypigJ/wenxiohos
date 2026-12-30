// Local history of successfully opened cloud commands. This database is never
// exported by Library, and the original text is never a preference or log key.
import { common } from '@kit.AbilityKit'
import { relationalStore } from '@kit.ArkData'
import { Link, libraryLink, validShareCode } from './Links'

export interface CommandRecord {
  id: number
  platform: string
  text: string
  url: string
  code: string
  count: number
  created: number
}

function commandAddress(platform: string, url: string): boolean {
  if (platform === 'quark') return /^https:\/\/pan\.quark\.cn\/s\/[\w-]{1,128}$/.test(url)
  if (platform === 'uc') return /^https:\/\/drive\.uc\.cn\/s\/[\w-]{1,128}$/.test(url)
  if (platform === 'xunlei') return /^https:\/\/pan\.xunlei\.com\/s\/[\w-]{1,128}$/.test(url)
  return platform === 'c139' && /^https:\/\/yun\.139\.com\/shareweb\/\?linkCode=(?:[\w*~-]|%[0-9A-F]{2}){1,384}$/.test(url)
}

function validText(text: string): boolean {
  return !!text.trim() && text.length <= 2000 && !text.includes('\x00')
}

export class ParsedCommand {
  readonly platform: string
  readonly url: string
  readonly text: string
  readonly code: string
  readonly generation: number

  constructor(platform: string, text: string, link: Link, generation: number) {
    this.platform = platform
    this.text = text
    this.code = link.code
    this.generation = generation
    this.url = libraryLink(link)?.url ?? link.url
  }

  matches(link: Link): boolean {
    return link.platform === this.platform && (libraryLink(link)?.url ?? link.url) === this.url &&
      commandAddress(this.platform, this.url)
  }
}

export class CommandHistory {
  private static opening?: Promise<relationalStore.RdbStore>
  private static generation: number = 0

  // Capture this before resolving the command. A later clear invalidates both
  // outstanding cloud requests and saves still waiting for encrypted storage.
  static revision(): number { return CommandHistory.generation }

  private static async open(context: common.UIAbilityContext): Promise<relationalStore.RdbStore> {
    const config: relationalStore.StoreConfig = {
      name: 'wenxi_commands.db', encrypt: true, securityLevel: relationalStore.SecurityLevel.S4, allowRebuild: false
    }
    const db = await relationalStore.getRdbStore(context, config)
    await db.executeSql('CREATE TABLE IF NOT EXISTS commands (' +
      'id INTEGER PRIMARY KEY AUTOINCREMENT, platform TEXT NOT NULL, original TEXT NOT NULL, ' +
      'url TEXT NOT NULL, code TEXT NOT NULL, items INTEGER NOT NULL, created INTEGER NOT NULL, ' +
      'position INTEGER NOT NULL, UNIQUE(platform, original))')
    return db
  }

  private static store(context: common.UIAbilityContext): Promise<relationalStore.RdbStore> {
    if (!CommandHistory.opening) {
      CommandHistory.opening = CommandHistory.open(context).catch(() => {
        CommandHistory.opening = undefined
        throw new Error('无法打开口令历史')
      })
    }
    return CommandHistory.opening
  }

  static async record(context: common.UIAbilityContext, command: ParsedCommand, link: Link, count: number): Promise<void> {
    if (command.generation !== CommandHistory.generation || !validText(command.text) || !command.matches(link) ||
      (link.code && !validShareCode(link.platform, link.code)) || !Number.isSafeInteger(count) || count < 0) return
    // An empty command may have opened with a passcode from Favorites. Do
    // not copy that independently saved secret into the command's link.
    const code = link.code === command.code || link.manualCode ? link.code : ''
    const created = Date.now()
    const db = await CommandHistory.store(context)
    if (command.generation !== CommandHistory.generation) return
    // Keep the original row identity on exact repeats. The insertion order
    // remains meaningful even if the device clock changes or timestamps tie.
    db.beginTransaction()
    try {
      db.executeSync('INSERT OR REPLACE INTO commands (id, platform, original, url, code, items, created, position) ' +
        'VALUES ((SELECT id FROM commands WHERE platform = ? AND original = ?), ?, ?, ?, ?, ?, ?, ' +
        '(SELECT COALESCE(MAX(position), 0) + 1 FROM commands))',
        [command.platform, command.text, command.platform, command.text, command.url, code, count, created])
      db.executeSync('DELETE FROM commands WHERE id NOT IN (SELECT id FROM commands ORDER BY position DESC LIMIT 300)')
      db.commit()
    } catch {
      db.rollBack()
      throw new Error('未能保存口令历史')
    }
  }

  static async list(context: common.UIAbilityContext): Promise<CommandRecord[]> {
    const revision = CommandHistory.generation
    const db = await CommandHistory.store(context)
    if (revision !== CommandHistory.generation) return []
    const rows = await db.querySql('SELECT id, platform, original, url, code, items, created ' +
      'FROM commands ORDER BY position DESC LIMIT 300')
    const result: CommandRecord[] = []
    try {
      if (revision !== CommandHistory.generation) return []
      while (rows.goToNextRow()) {
        const item: CommandRecord = { id: rows.getLong(0), platform: rows.getString(1), text: rows.getString(2),
          url: rows.getString(3), code: rows.getString(4), count: rows.getLong(5), created: rows.getLong(6) }
        if (commandAddress(item.platform, item.url) && validText(item.text) &&
          (!item.code || validShareCode(item.platform, item.code))) result.push(item)
      }
    } finally { rows.close() }
    return result
  }

  static async clear(context: common.UIAbilityContext, id?: number): Promise<void> {
    CommandHistory.generation++
    const db = await CommandHistory.store(context)
    if (id === undefined) db.executeSync('DELETE FROM commands')
    else db.executeSync('DELETE FROM commands WHERE id = ?', [id])
  }
}
