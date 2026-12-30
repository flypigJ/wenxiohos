// Drive and share protocol fixtures are synthetic. The network and account
// store are replaced; requests cannot leave this process.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { createHash } from 'node:crypto'
import { loadDrive } from './support/drive.mjs'

const source = ['core/Providers.ts', 'core/Links.ts', 'cloud/Commands.ets', 'cloud/Files.ts',
  'cloud/Capabilities.ts', 'cloud/ContentLinks.ts', 'cloud/ExtraShares.ets', 'cloud/ShareSession.ets']
  .map(path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('rcp', 'util', 'packShare', 'unpackShare', 'MobileCommand',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn {ShareSession, parseLinks, mobileCommand}')
const account = '13800000000'
const auth = 'Basic ' + Buffer.from('pc:' + account + ':fixture-token').toString('base64')
const cookie = 'authorization=' + encodeURIComponent(auth) + '; skey=local-only'
const success = data => ({ resultCode: '0', data })
const general = (entry = {}) => success({ getOutLinkGeneralResp: { outLinkGeneral: [
  { linkID: 'resolved-share', passwd: 'A123', ...entry }
] } })
const folder = { caID: 'folder+%', caName: '分享子目录', udTime: '20260922192512' }
const file = { coID: 'file-1', coName: '第一集.mp4', coSize: '1073741824' }
const page = (extra = {}) => success({ nodNum: 10, caLst: null, coLst: [file], nextPageCursor: null, ...extra })
const command = '中国移动云盘 /*a+b&%:/ 提取码为【A4bc1234】'

function fixture(replies, text = command, binding, store) {
  const state = { active: true, raw: cookie, calls: [], closed: 0 }
  const rcp = {
    Request: class {
      constructor(url, method, headers, body) { Object.assign(this, { url, method, headers, body: JSON.parse(body) }) }
    },
    createSession: config => ({
      async fetch(request) {
        assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
        state.calls.push(request)
        const next = replies.shift()
        assert.ok(next, 'unexpected request')
        const value = typeof next === 'function' ? next(state) : next
        if (value instanceof Error) throw value
        const text = typeof value === 'string' ? value : JSON.stringify(value)
        request.destination(new TextEncoder().encode(text).buffer)
        return { statusCode: value.http ?? 200 }
      },
      cancel() {}, close() { state.closed++ }
    })
  }
  const AccountStore = store ?? {
    active(platform) {
      assert.equal(binding, undefined)
      return { platform, cookie: true, access: state.raw }
    },
    copyLogin(bound, platform) {
      assert.equal(bound, binding)
      return { platform, cookie: true, access: state.raw }
    },
    async confirm(login) { return state.raw === login.access },
    valid(login, bound) { return bound === binding && (bound ? bound.valid() : state.active) && state.raw === login.access }
  }
  const crypto = { createMd(name) {
    const h = createHash(name)
    return { async update(v) { h.update(v.data) }, async digest() { return { data: h.digest() } } }
  } }
  const { util, MobileCommand } = loadDrive(['drives/Session.ets', 'drives/Mobile.ets',
    'shares/MobileCommand.ets'], ['util', 'MobileCommand'],
    { AccountStore, crypto })
  const api = build(rcp, util, async plain => plain, async raw => raw.replace(/^packed:/, ''), MobileCommand)
  const [link] = api.parseLinks(text.startsWith('https:') ? text : api.mobileCommand(text))
  assert.equal(link.platform, 'c139')
  state.link = link
  state.session = new api.ShareSession(link, binding)
  return state
}

test('Mobile command uses signed lookup once and only its returned link ID for child and empty directory reads', async () => {
  const s = fixture([general(), page({ caLst: [folder], coLst: null }),
    'packed:' + JSON.stringify(success({ getOutLinkInfoResp: { nodNum: 1, coLst: { outLinkCoInfo: file } } })),
    page({ coLst: null })])
  assert.equal(s.link.code, 'A4bc1234')
  const [entry] = await s.session.list('')
  assert.equal(entry.id, folder.caID)
  assert.equal(entry.folder, true)
  assert.ok(entry.modified)
  assert.equal(s.session.usesAccount(), true)
  const child = s.session.fork()
  const [movie] = await child.list(entry.id, [entry])
  assert.equal(movie.bytes, Number(file.coSize))
  assert.ok(!JSON.stringify([entry, movie]).includes('fixture-token'))
  assert.deepEqual(await s.session.list('empty-child'), [])
  assert.deepEqual(s.calls[0].body.getOutLinkGeneralReq, {
    account, linkCode: 'a+b&%', linkCodeType: 1, passwd: 'A4bc1234', isPasswd: 0
  })
  assert.deepEqual(s.calls.slice(1).map(r => r.body.getOutLinkInfoReq.pCaID), ['root', folder.caID, 'empty-child'])
  for (const [i, request] of s.calls.entries()) {
    assert.equal(request.url, 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink/' +
      (i ? 'getOutLinkInfoV6' : 'getOutLinkGeneral'))
    assert.equal(request.method, 'POST')
    assert.equal(request.headers.Authorization, auth)
    assert.equal(request.headers.Cookie, undefined)
    assert.match(request.headers['mcloud-sign'], /,[a-f0-9]{16},[A-F0-9]{32}$/)
    assert.ok(!JSON.stringify(request.headers).includes('local-only'))
    if (i) {
      const values = request.body.getOutLinkInfoReq
      assert.equal(values.linkID, 'resolved-share')
      assert.equal(values.passwd, 'A4bc1234')
      assert.equal(values.linkCode, undefined)
      assert.equal(values.linkCodeType, undefined)
      assert.equal(values.account, account)
      assert.equal(values.caSrt, 0)
      assert.equal(values.coSrt, 0)
    }
  }
  assert.equal(s.closed, 4)
})

test('Chinese command follows short web cursor pages, retains resolved password and revalidates before transfer', async () => {
  const first = page({ coLst: [{ ...file, coID: 'first' }], coLength: '1', nextPageCursor: 'more' })
  const s = fixture([general(), first, page(), first, page()], '「一二三四五六七八九」')
  const rows = await s.session.list('')
  assert.equal(s.calls[0].body.getOutLinkGeneralReq.linkCodeType, 2)
  assert.deepEqual(rows.map(item => item.id), ['first', 'file-1'])
  assert.deepEqual(s.calls.slice(1).map(r => r.body.getOutLinkInfoReq.bNum), [1, 201])
  const request = await s.session.prepareRestore([rows[1]], [], () => true, true)
  assert.equal(request.shareId, 'resolved-share')
  assert.equal(request.code, 'A123')
  assert.equal(request.items[0].id, 'file-1')
  assert.ok(!JSON.stringify(request).includes(auth))
})

test('Mobile passcode refuses ambiguous results, changed entries, incomplete pagination and permission denials', async () => {
  for (const replies of [
    [success({ outLinkGeneral: [] })], [success({ outLinkGeneral: [{ linkID: 'one' }, { linkID: 'two' }] })],
    [general({ linkID: '' })], [general({ linkId: 'different' })], [general(), page({ coLength: '2' })],
    [general(), page({ coLst: null, nextPageCursor: 'next' })], [general(), page({ coLst: [{ ...file, coSize: '-1' }] })],
    [general(), page({ nextPageCursor: 'next' }), page()], [general(), success({ nodNum: 2, coLst: [file] })],
    [general(), page({ linkID: 'another' })], [general(), page({ nextPageCursor: 5 })]
  ]) {
    const s = fixture(replies)
    await assert.rejects(s.session.list(''))
  }
  for (const replies of [
    [general({ canDownload: false }), page()], [general(), page({ allowTransfer: false })]
  ]) {
    const s = fixture(replies)
    const [row] = await s.session.list('')
    assert.ok(row.downloadBlocked || row.restoreBlocked)
  }
})

test('Mobile command login, expiry, cancellation, account switching and bad links do not yield stale pages', async () => {
  const missing = fixture([])
  missing.raw = ''
  await assert.rejects(missing.session.list(''), /登录/)
  assert.equal(missing.session.loginRequired, true)
  assert.equal(missing.calls.length, 0)
  for (const reply of [{ http: 401 }, { resultCode: '200000401' }]) {
    const s = fixture([reply])
    await assert.rejects(s.session.list(''), /登录已过期/)
    assert.equal(s.session.loginRequired, true)
  }
  for (const reply of [{ http: 307 }, new Error('https://example.test/?cookie=should-never-show'),
    s => { s.active = false; return general() }, s => { s.raw = ''; return general() },
    s => { s.session.cancel(); return general() }]) {
    const s = fixture([reply])
    await assert.rejects(s.session.list(''), error => !/should-never-show|fixture-token|https:/.test(error.message))
    assert.equal(s.calls.length, 1)
  }
  for (const query of ['linkCode=A&linkCode=B', 'linkCode=A&linkID=B', 'linkCode=%0A', 'linkCode=%GG']) {
    const s = fixture([], 'https://yun.139.com/shareweb/?' + query)
    await assert.rejects(s.session.list(''))
    assert.equal(s.calls.length, 0)
  }
})

test('Mobile manual destination rechecks its selected identity and ordinary links remain anonymous', async () => {
  let live = true
  const binding = { platform: 'c139', valid: () => live }
  const alternate = fixture([general(), () => { live = false; return page() }], command, binding)
  await assert.rejects(alternate.session.list(''), /变更/)
  assert.equal(alternate.calls.length, 2)
  const normal = fixture([general(), page()], 'https://yun.139.com/w/i/normal')
  normal.raw = ''
  assert.equal((await normal.session.list(''))[0].id, file.coID)
  assert.equal(normal.session.usesAccount(), false)
  assert.ok(normal.calls.every(r => !r.headers.Authorization && !r.headers['mcloud-sign']))
})

test('A refreshed Mobile command cannot transfer a same-name, same-ID item from a different resolved share', async () => {
  const before = fixture([general(), page()])
  const [item] = await before.session.list('')
  const changed = fixture([general({ linkID: 'replacement' }), page()])
  await assert.rejects(changed.session.prepareRestore([item], [], () => true, true), /变化/)
  assert.equal(changed.calls.length, 2)
})

test('The real AccountStore supplies its selected Mobile page login and invalidates a fork after switching away and back', async () => {
  const row = (id, access) => ({ id, label: id, login: { platform: 'c139', cookie: true, access,
    subject: '', client: '', device: '' } })
  const second = 'Basic ' + Buffer.from('pc:13800000001:other-fixture').toString('base64')
  const book = { active: 'first', entries: [row('first', cookie), row('second', 'authorization=' + encodeURIComponent(second))] }
  const db = { async executeSql() {}, async querySql(sql) {
    let first = !sql.includes('cloud_marks')
    return { goToNextRow() { if (!first) return false; first = false; return true },
      getString: i => i ? JSON.stringify(book) : 'c139', close() {} }
  } }
  const { AccountStore } = loadDrive(['../core/Providers.ts', 'AccountCookies.ets', 'drives/Session.ets',
    '../media/CloudMarks.ets', 'AccountStore.ets'], ['AccountStore'], {
    relationalStore: { SecurityLevel: { S4: 4 }, getRdbStore: async () => db },
    preferences: { getPreferencesSync: () => ({ getSync: () => false }) }
  })
  await AccountStore.init({})
  const s = fixture([general(), page()], command, undefined, AccountStore)
  await s.session.list('')
  assert.equal(s.calls[1].headers.Authorization, auth)
  const child = s.session.fork()
  await AccountStore.select('c139', 'second')
  const newer = fixture([general(), page()], command, undefined, AccountStore)
  await newer.session.list('')
  assert.equal(newer.calls[0].headers.Authorization, second)
  await AccountStore.select('c139', 'first')
  await assert.rejects(child.list('folder'), /变更/)
  assert.equal(s.calls.length, 2)
})
