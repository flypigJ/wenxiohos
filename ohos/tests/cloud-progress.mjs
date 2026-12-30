// Exercise only numeric metadata, the real SQLite statements in memory and
// decoder events. No files, playback content, account data or network I/O.
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { DatabaseSync } from 'node:sqlite'
import { test } from 'node:test'
import { providers } from '../entry/src/main/ets/core/Providers.ts'
import { contentMd5, hasPikpakRevision } from '../entry/src/main/ets/cloud/Files.ts'
import { nativeManagement } from '../entry/src/main/ets/cloud/Capabilities.ts'
import { resumeAt } from '../entry/src/main/ets/media/PlaybackModel.ts'

const source = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
  .replace(/^import [^']*'[^']*'\s*$/gm, '')
const body = file => source(file).replace(/^export /gm, '')
const js = code => stripTypeScriptTypes(code, { mode: 'transform' })
const { classify, hostOf, publicShareRoute } = new Function('providers', js(body('core/Links.ts')) +
  '\nreturn { classify, hostOf, publicShareRoute }')(providers)
const build = new Function('hash', 'util', 'AccountStore', 'resumeAt', 'nativeManagement', 'contentMd5',
  'hasPikpakRevision', 'classify', 'hostOf', 'publicShareRoute',
  js(['media/CloudMarks.ets', 'cloud/CloudProgress.ets'].map(body).join('\n')) +
  '\nreturn { CloudMarks, withCloudProgress }')
const hash = { createHash(algorithm) {
  const digest = createHash(algorithm)
  return { update: bytes => digest.update(new Uint8Array(bytes)), digest: () => digest.digest('hex') }
} }
const util = { TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text) } } }
const duration = 120000

async function setup(t) {
  const sql = new DatabaseSync(':memory:')
  t.after(() => sql.close())
  const execute = (statement, values = []) => sql.prepare(statement).run(...values)
  const db = {
    execute, executeSql: execute,
    querySql(statement) {
      const rows = sql.prepare(statement).all().map(row => Object.values(row))
      let i = -1
      const get = column => rows[i][column]
      return { goToNextRow: () => ++i < rows.length, getString: get, getLong: get, close() {} }
    }
  }
  const state = { owner: randomUUID(), generation: 0, expired: false, web: false }
  const store = {
    ownerId: () => state.owner, watching() {
      const generation = state.generation
      return () => generation === state.generation
    },
    expired: () => state.expired, knownWeb: () => state.web, ownerAvailable: (_, id) => state.owner === id
  }
  const { CloudMarks: marks, withCloudProgress: progress } = build(hash, util, store, resumeAt, nativeManagement,
    contentMd5, hasPikpakRevision, classify, hostOf, publicShareRoute)
  let pending = Promise.resolve()
  const attach = () => marks.attach(db, operation => { pending = pending.then(operation) })
  await attach()
  const bind = ({ platform = 'quark', share = '', authenticated = false, ...extra } = {}) => {
    const row = { id: '1', bytes: 1024, modified: 1, ...extra }
    const link = { platform, url: providers.find(p => p.id === platform)?.home }
    return progress(undefined, link, [], [row], row, !share, authenticated, share)?.progress(0)
  }
  const stored = () => sql.prepare('SELECT * FROM cloud_marks ORDER BY rowid').all()
  return { bind, progress, marks, state, attach, db, stored, flush: () => pending }
}

test('only a digest, platform, local owner and playback times survive reopen', async t => {
  const { bind, state, stored, flush, attach } = await setup(t)
  const mark = bind()
  mark.write(24100, duration)
  assert.equal(mark.read(), 24100)
  assert.equal(mark.read(duration + 1), 0)
  await flush()
  const [entry] = stored()
  assert.deepEqual(Object.keys(entry), ['provider', 'owner', 'fingerprint', 'position', 'duration'])
  assert.equal(entry.provider, 'quark')
  assert.equal(entry.owner, state.owner)
  assert.match(entry.fingerprint, /^[a-f0-9]{64}$/)
  await attach()
  assert.equal(mark.read(), 0)
  const restored = bind()
  assert.equal(restored.read(duration), 24100)
  restored.write(4999, duration)
  assert.equal(restored.read(), 0)
  restored.write(30000, duration)
  restored.write(duration - 3000, duration)
  await flush()
  assert.equal(stored().length, 0)
})

test('original identity isolates file, version, drive, space, share and owner', async t => {
  const { bind, progress, state, flush } = await setup(t)
  bind().write(10000, duration)
  bind({ platform: 'aliyun', spaceId: '1' }).write(20000, duration)
  bind({ share: '1' }).write(30000, duration)
  const digest = '1'.repeat(32)
  bind({ modified: undefined, md5: digest }).write(40000, duration)
  bind({ platform: 'baidu', grant: '1' }).write(50000, duration)
  await flush()
  assert.equal(bind().read(), 10000)
  assert.equal(bind({ platform: 'aliyun', spaceId: '1' }).read(), 20000)
  assert.equal(bind({ share: '1' }).read(), 30000)
  assert.equal(bind({ modified: undefined, md5: digest }).read(), 40000)
  assert.equal(bind({ platform: 'baidu', id: '2', grant: '1' }).read(), 50000)
  for (const options of [{ id: '2' }, { modified: 2 }, { bytes: 1025 }, { platform: 'uc' }, { share: '2' },
    { platform: 'aliyun', spaceId: '2' }, { platform: 'baidu', grant: '2' }, { md5: '2'.repeat(32) }]) {
    assert.equal(bind(options).read(), 0)
  }
  for (const options of [{ modified: undefined }, { bytes: 0 }, { exactBytes: false }, { downloadBlocked: true },
    { platform: 'baidu' }, { platform: 'aliyun' }, { share: '/' }, { modified: NaN }, { id: '.' },
    { platform: 'uc', contentRevision: '0' }, { platform: 'pikpak', contentRevision: '0' }]) {
    assert.equal(bind(options), undefined)
  }
  const alias = { id: '1', grant: '1', bytes: 1024, modified: 1 }
  assert.equal(progress(undefined, { platform: 'baidu' }, [], [alias, { ...alias, id: '2' }],
    alias, true, false, ''), undefined)
  state.owner = randomUUID()
  assert.equal(bind().read(), 0)
  state.owner = ''
  assert.equal(bind(), undefined)
  assert.equal(bind({ share: '1' }).read(), 0)
  assert.equal(bind({ share: '1', authenticated: true }), undefined)
  state.web = true
  assert.equal(bind({ share: '1' }), undefined)
})

test('an account switch invalidates old callbacks, signout also removes pending writes and stored rows', async t => {
  const { bind, state, flush, db, marks, stored, attach } = await setup(t)
  const first = state.owner
  const before = bind()
  before.write(10000, duration)
  await flush()
  state.generation++
  state.owner = randomUUID()
  bind().write(20000, duration)
  await flush()
  state.generation++
  state.owner = first
  before.write(30000, duration)
  assert.equal(before.read(), 0)
  const current = bind()
  assert.equal(current.read(), 10000)
  const pending = bind({ id: '2' })
  pending.write(40000, duration)
  marks.revoke('quark', first)
  await marks.erase(db, 'quark', first)
  assert.equal(current.read(), 0)
  pending.write(50000, duration)
  await flush()
  assert.deepEqual(stored().map(row => row.position), [20000])
  await attach()
  assert.equal(bind().read(), 0)
  await marks.erase(db, '', '')
  marks.revoke('', '')
  assert.equal(stored().length, 0)
})

test('evict least recently written rows in memory and SQLite, including after a restart', async t => {
  const { bind, flush, stored, attach } = await setup(t)
  for (let id = 1; id <= 257; id++) bind({ id: String(id) }).write(10000 + id, duration)
  assert.equal(bind().read(), 0)
  await flush()
  assert.equal(stored().length, 256)
  await attach()
  assert.equal(bind().read(), 0)
  assert.equal(bind({ id: '2' }).read(), 10002)
})

// Isolate directory order and player state from file types and native media.
const list = new Function('kind', 'extension', 'mimeOf', js(body('media/FolderCaptions.ets') + '\n' + body('cloud/FolderPlaylist.ets')) +
  '\nreturn folderPlaylist')(() => 'media', () => '', () => 'video/')
const panel = source('media/MediaPanel.ets').split(/  @(?:Local)?Builder/)[0]
  .replace(/^export \{ MediaItem \}/m, '').replace(/@Component\s+export struct /, 'class ')
  .replace(/@(Prop|State) /g, '') + '\n}'
const Panel = new Function('deviceInfo', 'media', 'Scroller', 'XComponentController', 'online',
  js([body('media/PlaybackModel.ts'), body('media/MediaFormat.ts'), panel].join('\n')) +
  '\nreturn MediaPanel')({ sdkApiVersion: 26 }, { PlaybackSpeed: {} }, class {}, class {}, () => false)

test('same display label, skipped rows and reordered episodes keep distinct clocks and current decoder', async t => {
  const { progress, state, flush } = await setup(t)
  const rows = [1, 2, 3].map(id => ({ id: String(id), bytes: 1024, name: 'A', modified: 1 }))
  rows[1].downloadBlocked = true
  const first = rows[0]
  const buildList = () => progress(list(rows, first, true, () => () => assert.fail('no lookup')),
    { platform: 'quark' }, [], rows, first, true, false, '')
  const folder = buildList()
  assert.deepEqual(folder.items.map((_, i) => folder.episode(i).sourceIndex), [0, 2])
  assert.equal(folder.progress(-1), undefined)
  assert.equal(folder.progress(2), undefined)
  const p = new Panel()
  const seeks = []
  Object.assign(p, { cloud: true, ready: true, foreground: true, folder, playlist: folder.items, duration,
    currentIndex: 0, playhead: 11100, activeMark: folder.progress(0), cancelScrub() {}, closePanel() {},
    videoSize() {}, keepOn() {}, setControls() {}, readTracks() {}, bindSession() {}, showHint() {},
    async release() { this.generation++ }, seek(position) { seeks.push(position); return true } })
  folder.progress(1).write(20200, duration)
  p.chooseEpisode(1)
  await Promise.resolve()
  assert.equal(p.currentIndex, 1)
  assert.equal(folder.progress(0).read(), 11100)
  assert.equal(p.episodeProgress(0), '00:11')
  assert.equal(p.activeMark.read(), 20200)
  const player = { duration, async play() {} }
  await p.onState(player, 'prepared', p.generation)
  assert.deepEqual(seeks, [20200])
  p.persist(0)
  assert.equal(p.activeMark.read(), 20200)
  p.observePosition(20200)
  p.persist(44400)
  rows.reverse()
  const reversed = buildList()
  assert.equal(reversed.initial, 1)
  assert.equal(reversed.progress(0).read(), 44400)
  assert.equal(reversed.progress(1).read(), 11100)
  p.resumeEnabled = false
  assert.equal(p.episodeProgress(0), '')
  p.persist(55500)
  assert.equal(p.activeMark.read(), 44400)
  p.resumeEnabled = true
  p.autoNext = false
  p.finish()
  assert.equal(reversed.progress(0).read(), 0)
  assert.equal(reversed.progress(1).read(), 11100)
  await flush()
  state.expired = true
  assert.equal(p.episodeProgress(0), '')
  assert.equal(reversed.progress(1), undefined)
})

test('background prepare waits for foreground and an invalid owner cannot update the active mark', async t => {
  const { bind, flush } = await setup(t)
  const p = new Panel()
  const activeMark = bind()
  activeMark.write(20100, duration)
  const seeks = []
  Object.assign(p, { cloud: true, foreground: false, activeMark, isAudio: true,
    readTracks() {}, bindSession() {}, showHint() {}, seek(position) { seeks.push(position); return true } })
  await p.onState({ duration, play: () => assert.fail('hidden player') }, 'prepared', p.generation)
  p.persist(0)
  assert.equal(activeMark.read(), 20100)
  assert.deepEqual(seeks, [])
  p.foreground = true
  p.restoreRetry()
  assert.deepEqual(seeks, [20100])
  p.observePosition(20100)
  p.checkAccount = () => false
  p.persist(35000)
  await flush()
  assert.equal(activeMark.read(), 20100)
})

test('no false resume hint or erasure of the last confirmed position if a decoder rejects seek', async t => {
  const { bind, flush } = await setup(t)
  const p = new Panel()
  const activeMark = bind()
  activeMark.write(37000, duration)
  const messages = []
  const player = { duration, seek() { throw Error('unsupported') }, async play() {} }
  Object.assign(p, { player, cloud: true, foreground: true, activeMark, isAudio: true, syncSession() {},
    readTracks() {}, bindSession() {}, showHint(label) { messages.push(label) }, tip(label) { messages.push(label) } })
  await p.onState(player, 'prepared', p.generation)
  assert.deepEqual(messages, ['当前媒体不支持跳转'])
  assert.equal(p.playhead, 0)
  p.persist(0)
  await flush()
  assert.equal(activeMark.read(), 37000)
})
