// Native thumbnail requests and page lifecycle, with in-memory stand-ins for RCP, ImageKit and account state.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['ContentLinks.ts', 'AccountCookies.ets', 'ThumbnailReader.ets', 'ThumbnailSession.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/cloud/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const make = new Function('rcp', 'image', 'AccountStore', 'accountCookie', 'setInterval', 'clearInterval',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn { ThumbnailSession, protectedThumbnail }')
const api = { quark: 'drive-pc.quark.cn', uc: 'pc-api.uc.cn' }
const root = p => 'https://' + api[p] + '/1/clouddrive/'
const url = (p, i = 0) => root(p) + 'file/video/thumbnail?fid=' + i
const tick = () => new Promise(resolve => setImmediate(resolve))
const redirect = location => ({ status: 302, headers: { Location: location }, chunks: [] })

function fixture(platform, responses = [], share = false) {
  const state = { version: 0, cookie: 'synthetic-' + platform, expired: false, legacy: false, reads: [],
    requests: [], closed: 0, cancelled: 0, decoded: [], released: 0, unused: 0, timers: new Set(), shown: [] }
  const rcp = {
    Request: class {
      constructor(url, method, headers) { Object.assign(this, { url, method, headers }) }
    },
    createSession(options) {
      const config = options.requestConfiguration
      assert.equal(config.transfer.autoRedirect, false)
      const client = {
        async fetch(req) {
          state.requests.push(req)
          const response = responses.shift() ?? {}
          await response.wait
          const headers = response.headers ?? { 'Content-Type': 'image/jpeg' }
          config.tracing?.httpEventsHandler?.onHeaderReceive?.(headers)
          for (const part of response.chunks ?? [3]) {
            if (client.stopped) break
            req.destination(new ArrayBuffer(part))
          }
          return { statusCode: response.status ?? 200, headers }
        },
        cancel() { state.cancelled++; client.stopped = true },
        close() { state.closed++; client.stopped = true }
      }
      return client
    }
  }
  const image = {
    createImageSource(data) {
      state.decoded.push(data.byteLength)
      return {
        async getImageInfo() { return { size: state.size ?? { width: 960, height: 480 }, mimeType: 'image/jpeg' } },
        async createPixelMap(options) {
          await state.decodeWait
          return { ...options.desiredSize, async release() { state.unused++ } }
        },
        async release() { state.released++ }
      }
    }
  }
  const account = {
    watching(p) {
      const generation = state.version
      return () => p === platform && generation === state.version
    },
    expired: () => state.expired, legacy: () => state.legacy,
    knownWeb: () => !!state.known, ownerId: () => state.owner ?? ''
  }
  const kit = make(rcp, image, account, async origin => {
    state.reads.push(origin)
    if (origin !== root(platform)) throw Error('wrong provider')
    return state.cookie
  }, f => { state.timers.add(f); return 1 }, () => state.timers.clear())
  const session = new kit.ThumbnailSession(platform, share)
  return Object.assign(state, { ...kit, session, watch: (value = url(platform)) =>
    session.watch(value, frame => state.shown.push(frame)), pulse: () => Promise.all([...state.timers].map(f => f())) })
}

test('all three official paths receive only the current Quark or UC account', async () => {
  for (const p of ['quark', 'uc']) {
    for (const path of ['thumbnail', 'preview', 'video/thumbnail']) {
      const s = fixture(p)
      const value = root(p).replace('.cn/', '.cn:443/') + 'file/' + path + '?fid=sample'
      assert.equal(s.protectedThumbnail(value), p)
      const stop = s.watch(value)
      await tick()
      assert.equal(s.requests.length, 1)
      const [req] = s.requests
      assert.equal(req.url, value)
      assert.equal(req.method, 'GET')
      assert.deepEqual(req.headers, { 'User-Agent': 'Mozilla/5.0', Referer: p === 'quark' ? 'https://pan.quark.cn/' :
        'https://drive.uc.cn/', Cookie: s.cookie })
      assert.deepEqual([...new Set(s.reads)], [root(p)])
      assert.equal(s.closed, 1)
      assert.equal(s.released, 1)
      assert.equal(s.shown.length, 1)
      assert.ok(s.shown[0].width <= 320 && s.shown[0].height * 2 === s.shown[0].width)
      stop()
      assert.equal(s.timers.size, 0)
    }
  }
})

test('anonymous images and lookalikes never acquire a protected request or account', async () => {
  const s = fixture('quark')
  for (const invalid of [url('uc'), 'https://img.quark.cn/cover.jpg', url('quark').replace('https:', 'http:'),
    url('quark').replace('.cn/', '.cn.evil.test/'), url('quark').replace('.cn/', '.cn:8443/'),
    url('quark').replace('drive-pc', 'user:pass@drive-pc'), url('quark').replace('drive-pc', 'sub.drive-pc'),
    url('quark').replace('thumbnail', 'thumbnail/'), url('quark').replace('video/', 'video%2F'),
    url('quark').replace('video/', 'other/../video/'), url('quark') + '#part', url('quark') + '%0d%0a',
    url('quark') + '&__pus=other', url('quark') + '&access_token=other']) s.watch(invalid)
  await tick()
  assert.equal(s.protectedThumbnail('https://img.quark.cn/cover.jpg'), '')
  assert.equal(s.reads.length + s.requests.length + s.timers.size, 0)
  for (const cookie of ['', 'bad\r\nOther: value']) {
    const missing = fixture('quark')
    missing.cookie = cookie
    missing.watch()
    await tick()
    assert.equal(missing.requests.length, 0)
  }
})

test('only a guest share may attempt a protected URL anonymously, never retry a denied request', async () => {
  const guest = fixture('quark', [], true)
  guest.cookie = ''
  guest.legacy = true
  guest.watch()
  await tick()
  assert.equal(guest.requests.length, 1)
  assert.equal(guest.requests[0].headers.Cookie, undefined)
  assert.ok(guest.shown[0])
  const denied = fixture('quark', [{ status: 403 }], true)
  denied.watch()
  await tick()
  assert.equal(denied.requests.length, 1)
  assert.equal(denied.shown.length, 0)
  assert.equal(denied.timers.size, 0)
  for (const state of [{ expired: true }, { known: true }, { owner: 'saved' }]) {
    const stale = fixture('quark', [], true)
    Object.assign(stale, state, { cookie: '' })
    stale.watch()
    await tick()
    assert.equal(stale.requests.length, 0)
  }
})

test('manual HTTPS CDN hops never inherit a cookie, even on return to the API', async () => {
  const s = fixture('quark', [redirect('https://img.quark.cn/cover.jpg'), redirect(url('quark', 2)), {}])
  s.watch()
  await tick()
  assert.deepEqual(s.requests.map(req => req.headers.Cookie), [s.cookie, undefined, undefined])
  assert.equal(s.shown.length, 1)
  assert.equal(s.closed, 3)
  for (const invalid of ['https://other.invalid/a', 'http://img.quark.cn/a', '//img.quark.cn/a',
    'https://name@img.quark.cn/a', 'https://img.quark.cn/a?cookie=value', url('quark')]) {
    const bad = fixture('quark', [redirect(invalid)])
    bad.watch()
    await tick()
    assert.equal(bad.requests.length, 1)
    assert.equal(bad.shown.length, 0)
  }
})

test('bounded streaming, invalid status, partial data and excessive dimensions fall back to the file icon', async () => {
  const max = 2 * 1024 * 1024
  for (const response of [{ status: 401 }, { status: 403 }, { chunks: [] }, { headers: { 'Content-Length': String(max + 1) } },
    { chunks: [max, 1] }, { status: 206, headers: { 'Content-Range': 'bytes 0-2/4' } },
    { headers: { 'Content-Type': 'text/html' } }, { headers: { 'Content-Length': '5' } }]) {
    const s = fixture('uc', [response])
    s.watch()
    await tick()
    assert.equal(s.closed, 1)
    assert.equal(s.decoded.length + s.shown.length, 0)
    if (response.chunks?.length) assert.equal(s.cancelled, 1)
  }
  const ok = fixture('uc', [{ chunks: [max - 2, 2] }])
  ok.watch()
  await tick()
  assert.deepEqual(ok.decoded, [max])
  const large = fixture('uc')
  large.size = { width: 30000, height: 30000 }
  large.watch()
  await tick()
  assert.equal(large.shown.length, 0)
  assert.equal(large.released, 1)
})

test('stale completions, active account changes and legacy-cookie rotation cannot reveal a previous image', async () => {
  const gate = Promise.withResolvers()
  const stale = fixture('uc')
  stale.decodeWait = gate.promise
  stale.watch()
  await tick()
  stale.version += 2
  gate.resolve()
  await tick()
  assert.equal(stale.shown.some(Boolean), false)
  assert.equal(stale.unused, 1)
  assert.equal(stale.released, 1)
  for (const legacy of [false, true]) {
    const s = fixture('quark')
    s.legacy = legacy
    s.watch()
    await tick()
    assert.ok(s.shown[0])
    if (legacy) s.cookie = 'different'
    else s.expired = true
    await s.pulse()
    await tick()
    assert.equal(s.shown.at(-1), undefined)
    assert.equal(s.timers.size, 0)
    s.watch(url('quark', 2))
    await tick()
    assert.equal(s.requests.length, 1)
  }
})

test('only visible cells share work in their page, dequeue on scroll and close outstanding requests on disposal', async () => {
  const gate = Promise.withResolvers()
  const s = fixture('uc', Array.from({ length: 7 }, () => ({ wait: gate.promise })))
  const stops = Array.from({ length: 7 }, (_, i) => s.watch(url('uc', i)))
  const same = s.watch(url('uc', 0))
  await tick()
  assert.ok(s.requests.length > 0 && s.requests.length <= 4)
  stops[0]()
  stops[6]()
  assert.equal(s.closed, 0)
  same()
  assert.ok(s.cancelled + s.closed > 0)
  gate.resolve()
  await tick()
  assert.equal(s.requests.length, 6)
  assert.equal(s.shown.length, 5)
  assert.equal(s.requests.some(req => req.url === url('uc', 6)), false)
  s.session.close()
  assert.equal(s.closed, 6)
  assert.equal(s.timers.size, 0)
  const next = fixture('uc')
  next.cookie = 'replacement'
  next.watch()
  await tick()
  assert.equal(next.requests[0].headers.Cookie, next.cookie)
  assert.ok(next.shown[0])
})

test('the icon releases its previous URL when a row is recycled before its image arrives', async () => {
  const icons = readFileSync(new URL('../entry/src/main/ets/cloud/FileIcons.ets', import.meta.url), 'utf8')
  const start = icons.indexOf('  aboutToAppear()', icons.indexOf('struct AccountThumbnailImage'))
  const lifecycle = icons.slice(start, icons.indexOf('  build()', start))
  const Cell = new Function(stripTypeScriptTypes('class Cell {\n' + lifecycle + '}', { mode: 'transform' }) +
    '\nreturn Cell')()
  const first = Promise.withResolvers()
  const s = fixture('uc', [{ wait: first.promise }, {}])
  const cell = Object.assign(new Cell(), { session: s.session, url: url('uc', 0) })
  cell.aboutToAppear()
  await tick()
  cell.url = url('uc', 1)
  cell.reload()
  await tick()
  assert.equal(s.cancelled, 1)
  const next = cell.frame
  assert.ok(next)
  first.resolve()
  await tick()
  assert.equal(cell.frame, next)
  assert.equal(s.decoded.length, 1)
  cell.aboutToDisappear()
  assert.equal(s.timers.size, 0)
})
