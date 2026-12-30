// Run the real folder binding, share receipts and refresh path. Only the
// account store and network-facing adapters are replaced with local fixtures.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const code = ['core/Providers.ts', 'core/Links.ts', 'cloud/Capabilities.ts', 'cloud/ContentLinks.ts',
  'cloud/Files.ts', 'cloud/AccountCookies.ets', 'cloud/ShareSession.ets', 'cloud/Original.ets',
  'media/MediaFormat.ts', 'media/FolderCaptions.ets', 'cloud/FolderPlaylist.ets'].map(source).join('\n')
const method = source('cloud/CloudPanel.ets').match(/  private mediaFolder\([^]*?\n  \}/)[0]
const headers = source('cloud/Pan123Content.ets').match(/function pan123Headers\([^]*?\n\}/)[0]
const build = new Function('AccountStore', 'DriveLogin', 'ExtraShares', 'Pan123Content', 'canList',
  stripTypeScriptTypes([code, headers, 'class Panel {', method, '}'].join('\n'), { mode: 'transform' }) +
  '\nreturn { Panel, ShareSession, downloadRefresh }')

async function fixture(owner = 'saved', code = '') {
  const state = { owner, version: 1, expired: false, events: [] }
  const account = {
    ownerId: () => state.owner, downloadId: () => state.owner, expired: () => state.expired,
    watching() { const version = state.version; return () => version === state.version }
  }
  const login = { async open() { state.events.push('personal'); return undefined } }
  class Listing {
    constructor(link, identity) {
      assert.equal(identity, '')
      assert.equal(link.code, code)
    }
    async list() {
      state.events.push('list')
      state.duringList?.()
      return ['01.mp4', '02.mp4', '02.zh.srt'].map((name, i) => ({ name, id: String(i + 1),
        bytes: 1024, folder: false, download: 'https://yun.123pan.cn/' + (state.reopened ? 'new/' : 'old/') + i }))
    }
    cancel() {}
  }
  class Ticket {
    async resolve(url, row) { state.events.push('resolve:' + row.id); return url }
  }
  const { Panel, ShareSession, downloadRefresh } = build(account, login, Listing, Ticket, id => id === 'pan123')
  const link = { platform: 'pan123', url: 'https://www.123pan.cn/s/test', code }
  const session = new ShareSession(link)
  const visible = await session.list('')
  state.reopened = true
  state.events = []
  const panel = Object.assign(new Panel(), { drive: false, session, link, visible, stack: [], downloadable: () => false })
  return { state, panel, visible, session, downloadRefresh, playlist: () => panel.mediaFolder(visible[0], session.usesAccount()) }
}

test('123 public playback uses a fresh anonymous receipt even with a saved personal account', async () => {
  for (const owner of ['', 'saved']) {
    const { playlist, state } = await fixture(owner)
    const list = playlist()
    assert.deepEqual(list.items.map(item => item.title), ['01.mp4', '02.mp4'])
    assert.equal(list.subtitles(1)[0].title, '02.zh.srt')
    assert.deepEqual(state.events, [])
    for (const [source, number] of [[list.episode(1), 1], [list.subtitles(1)[0], 2]]) {
      const ticket = await source.refresh(() => true)
      assert.equal(ticket.url, 'https://yun.123pan.cn/new/' + number)
      assert.deepEqual(Object.keys(ticket.headers).sort(), ['Referer', 'User-Agent'])
    }
    assert.deepEqual(state.events, ['list', 'resolve:2', 'list', 'resolve:3'])
  }
})

test('changing accounts, switching back, or expiring at any stage revokes the viewer', async () => {
  for (const moment of ['switched', 'returned', 'expired', 'during']) {
    const { state, playlist } = await fixture()
    const next = playlist().episode(1)
    if (moment === 'switched') state.owner = 'other'
    if (moment === 'returned') state.version += 2
    if (moment === 'expired') state.expired = true
    if (moment === 'during') state.duringList = () => { state.expired = true }
    await assert.rejects(next.refresh(() => true))
    assert.deepEqual(state.events, moment === 'during' ? ['list'] : [])
    if (state.expired) assert.equal(playlist(), undefined)
  }
})

test('a logged-in profile never downgrades a private share, a personal drive, or a queued download', async () => {
  const { state, panel, visible, session, playlist, downloadRefresh } = await fixture()
  assert.equal(downloadRefresh(panel.link, visible[0], [], false, false, ''), undefined)
  assert.equal(downloadRefresh(panel.link, visible[0], [], false, true, state.owner, state.owner), undefined)
  session.identity = 'private'
  assert.equal(playlist(), undefined)
  assert.equal(panel.mediaFolder(visible[0], false), undefined)
  panel.drive = true
  await assert.rejects(playlist().episode(1).refresh(() => true))
  assert.deepEqual(state.events, ['personal'])
})

test('if a 123 share starts using an account during reauthorization, stop before resolving any media', async () => {
  const { session, playlist, state } = await fixture()
  const next = playlist().episode(1)
  const proto = session.constructor.prototype
  const prepare = proto.prepareDownload
  proto.prepareDownload = async function (...args) {
    const rows = await prepare.call(this, ...args)
    this.identity = 'account-required'
    return rows
  }
  await assert.rejects(next.refresh(() => true))
  assert.deepEqual(state.events, ['list'])
})

test('the original share code remains required and a stale public receipt is not enough', async () => {
  const { playlist, panel, visible, state } = await fixture('saved', 'test-code')
  const list = playlist()
  assert.doesNotMatch(JSON.stringify(list), /test-code|saved|https:/)
  panel.link.code = ''
  await list.episode(0).refresh(() => true)
  assert.deepEqual(state.events, ['list', 'resolve:1'])
  visible[0].download = 'https://yun.123pan.cn/unlisted'
  assert.equal(playlist(), undefined)
})
