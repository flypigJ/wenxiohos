// Offline playback fixtures. Exercise the native loader callbacks and HTTP
// boundary without making requests or using real account information.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const formats = readFileSync(new URL('../entry/src/main/ets/media/MediaFormat.ts', import.meta.url), 'utf8')
  .replace(/^export /gm, '')
const source = ['core/Links.ts', 'media/MediaFormat.ts', 'media/OnlineReader.ets', 'media/CloudPlayback.ets']
  .map(path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8'))
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const load = new Function('rcp', 'media', stripTypeScriptTypes("const deviceInfo = {sdkApiVersion: 26}\n" + source, { mode: 'transform' }) +
  '\nreturn { kind, mimeOf, extension, officeFormat, OnlineReader, CloudPlayback, privateSource, previewError }')
const title = 'https://cdn.example.test/d/abc?temporary=fixture'
const auth = { 'User-Agent': 'demo', Cookie: 'session=fixture', Referer: 'https://example.test/' }
const flush = () => new Promise(resolve => setImmediate(resolve))

function fixture(handler) {
  const requests = [], options = [], cancelled = []
  let closed = 0
  const rcp = {
    Request: class {
      constructor(url, method, headers) { Object.assign(this, { url, method, headers }) }
    },
    createSession(opts) {
      options.push(opts)
      return {
        async fetch(req) { requests.push(req); return handler(req) },
        cancel(req) { cancelled.push(req) },
        close() { closed++ }
      }
    }
  }
  const media = {
    LoadingRequestError: { LOADING_ERROR_SUCCESS: 0, LOADING_ERROR_NO_RESOURCE: 2, LOADING_ERROR_ACCESS_DENIED: 4 },
    createMediaSourceWithUrl(url) {
      return { url, enableOfflineCache(value) { assert.equal(value, false) },
        setMediaResourceLoaderDelegate(loader) { this.loader = loader } }
    }
  }
  return { ...load(rcp, media), requests, options, cancelled, closed: () => closed }
}

function range(req, input, version = '"first"') {
  const [begin, end] = req.headers.Range.slice(6).split('-').map(Number)
  const last = Math.min(end, input.byteLength - 1)
  const data = input.subarray(begin, last + 1)
  const mid = data.length >> 1
  req.destination(data.slice(0, mid).buffer)
  req.destination(data.slice(mid).buffer)
  return { statusCode: 206, headers: {
    'Content-Range': ['bytes ' + begin + '-' + last + '/' + input.length],
    'content-type': 'video/mp4; charset=utf-8', 'content-length': String(data.length), ETag: version
  } }
}

function mediaTarget(f, total, accept, valid, headers = auth) {
  const errors = [], replies = [], results = [], output = []
  const stream = new f.CloudPlayback(title, headers, total, 'mp4', error => errors.push(error), valid)
  const { url, loader } = stream.source()
  assert.doesNotMatch(url, /cdn|temporary|fixture/)
  assert.equal(loader.open({url: 'https://outside.example.test/d'}), -1)
  const id = loader.open({
    url,
    respondHeader(handle, header) { assert.equal(handle, id); replies.push(header) },
    respondData(handle, offset, bytes) {
      assert.equal(handle, id)
      assert.ok(replies.length)
      const n = accept ? accept(offset, bytes) : bytes.byteLength
      if (n > 0) output.push([offset, Buffer.from(bytes, 0, n)])
      return n
    },
    finishLoading(handle, state) { assert.equal(handle, id); results.push(state) }
  })
  assert.ok(id > 0)
  return { loader, id, stream, replies, results, output, errors }
}

test('account revocation rejects in-flight, queued and cached ranges, and never swaps credentials', async () => {
  const data = Uint8Array.of(1, 2, 3, 4, 5)
  for (const mode of ['queued', 'in-flight', 'cached']) {
    let active = true, answer
    const headers = { Cookie: 'initial' }
    const f = fixture(req => {
      if (mode === 'in-flight') return new Promise(resolve => { answer = () => resolve(range(req, data)) })
      return range(req, data)
    })
    const p = mediaTarget(f, data.length, undefined, () => active, headers)
    headers.Cookie = 'other'
    p.loader.read(p.id, 0, 2)
    if (mode !== 'queued') await flush()
    active = false
    if (mode === 'in-flight') answer()
    if (mode === 'cached') p.loader.read(p.id, 2, 1)
    await flush()
    assert.equal(f.requests.length, mode === 'queued' ? 0 : 1)
    assert.equal(f.requests.every(r => r.headers.Cookie === 'initial'), true)
    assert.deepEqual(p.results, mode === 'cached' ? [0, 4] : [4])
    assert.equal(p.output.length, mode === 'cached' ? 1 : 0)
    assert.equal(p.errors.length, 1)
    assert.doesNotMatch(p.errors[0], /https:|initial|other|fixture/)
    assert.equal(f.closed(), 1)
  }
})

test('cloud file taps recognize native Office, text, image and audio types without relying on a signed URL suffix', () => {
  const f = fixture()
  for (const ext of ['doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'ofd']) {
    assert.equal(f.officeFormat(ext), true)
    assert.equal(f.kind('文档.' + ext.toUpperCase()), 'preview')
    assert.notEqual(f.mimeOf(ext), 'application/octet-stream')
  }
  for (const ext of ['png', 'avif', 'heif', 'pdf', 'md', 'js', 'xml']) {
    assert.equal(f.kind('a.' + ext), 'preview')
    assert.equal(f.extension('a.' + ext, title), ext)
    assert.notEqual(f.mimeOf(ext), 'application/octet-stream')
  }
  for (const ext of ['amr', 'opus', 'ape', 'm4a', 'mkv', 'mp4', 'ts', '3gp']) {
    assert.equal(f.kind('a.' + ext), 'media')
    assert.match(f.mimeOf(ext), /^(audio|video)\//)
  }
  assert.equal(f.kind('app.hap'), 'file')
  assert.equal(f.kind('archive.zip'), 'file')
})

test('only unsigned, public URLs can be handed off; account headers and redirects are confined to the selected object', async () => {
  const f = fixture(() => ({ statusCode: 302, headers: { Location: 'https://other.example.test/' } }))
  assert.equal(f.privateSource(title, {}, false), true)
  assert.equal(f.privateSource('https://host.example/a', auth, false), true)
  assert.equal(f.privateSource('https://host.example/a', {}, true), true)
  assert.equal(f.privateSource('https://host.example/a', {}, false), false)
  for (const url of ['http://cdn.example.test/a', 'https://example.test@evil.test/a', 'https://cdn.example.test/\rx']) {
    assert.throws(() => new f.OnlineReader(url, auth, true), /denied/)
  }
  assert.throws(() => new f.OnlineReader(title, { Cookie: 'demo\r\nHost:bad' }, true), /denied/)
  const reader = new f.OnlineReader(title, { ...auth, Host: 'wrong', Range: 'bytes=1-5' }, true)
  await assert.rejects(reader.read(512, 0), /redirect/)
  assert.equal(f.options[0].requestConfiguration.transfer.autoRedirect, false)
  assert.equal(f.requests.length, 1)
  assert.equal(f.requests[0].url, title)
  assert.deepEqual(f.requests[0].headers, { ...auth, 'Accept-Encoding': 'identity' })
  reader.close()
  reader.close()
  assert.equal(f.closed(), 1)
  await assert.rejects(reader.read(5, 0), /cancelled/)
})

test('preview reader bounds both declared and streamed size, handles text prefixes and rejects truncated body or error login', async () => {
  const data = new Uint8Array(1024).map((_, i) => i % 253)
  const f = fixture(req => range(req, data))
  const reader = new f.OnlineReader(title, auth, true)
  await assert.rejects(reader.read(128, data.length), /limit/)
  assert.equal(f.requests.length, 0)
  const block = await reader.read(128, data.length, 0)
  assert.equal(block.total, data.length)
  assert.deepEqual(new Uint8Array(block.data), data.slice(0, 128))
  reader.close()
  for (const [reason, status, headers, size] of [
    ['denied', 403, {}, 0], ['denied', 401, {}, 0], ['limit', 200, {}, 513],
    ['changed', 200, { 'content-length': '512' }, 511],
    ['changed', 206, { 'content-range': 'bytes 1-2/5' }, 2],
    ['changed', 206, { 'content-range': 'bytes 0-1/5' }, 2],
    ['changed', 200, { 'content-encoding': 'gzip' }, 2]
  ]) {
    const g = fixture(req => {
      req.destination(data.slice(0, size).buffer)
      return { statusCode: status, headers }
    })
    const input = new g.OnlineReader(title, auth, true)
    await assert.rejects(input.read(512, 0), new RegExp(reason))
    if (reason === 'limit') assert.equal(g.cancelled.length, 1)
    assert.doesNotMatch(g.previewError(reason), /fixture|https:|cookie/i)
    input.close()
  }
})

test('AVPlayer callback delivers the exact requested span, handles partial accepts and streams until EOF without a disk copy', async () => {
  const input = new Uint8Array(2 * 1024 * 1024 + 73).map((_, i) => i % 241)
  const f = fixture(req => range(req, input))
  const p = mediaTarget(f, 0, (_offset, data) => Math.min(data.byteLength, 13993))
  p.loader.read(p.id, 0, -1)
  assert.equal(f.requests.length, 0)
  await flush()
  assert.ok(f.requests.length >= 3)
  assert.equal(p.replies[0]['Content-Length'], String(input.length))
  assert.deepEqual(p.results, [0])
  let offset = 0
  for (const [pos, bytes] of p.output) {
    assert.equal(pos, offset)
    offset += bytes.length
  }
  assert.equal(offset, input.length)
  assert.ok(Buffer.concat(p.output.map(v => v[1])).equals(input))
  assert.ok(f.requests.every(req => req.url === title && req.headers.Cookie === auth.Cookie))
  assert.ok(f.requests.slice(1).every(req => req.headers['If-Range'] === '"first"'))
  assert.deepEqual(p.errors, [])
  p.stream.close()
  assert.equal(f.closed(), 1)
})

test('a blocked player resumes from the last block, while a seek cancels an old pending read and close suppresses late callbacks', async () => {
  const data = new Uint8Array(2 * 1024 * 1024 + 5).map((_, i) => i % 239)
  let backPressure = true, hold = false
  const delayed = []
  const f = fixture(req => hold ? new Promise(done => delayed.push(() => done(range(req, data)))) : range(req, data))
  const p = mediaTarget(f, data.length, (_offset, part) => backPressure ? -3 : part.byteLength)
  p.loader.read(p.id, 10, 1400)
  await flush()
  assert.deepEqual(p.output, [])
  assert.deepEqual(p.results, [])
  backPressure = false
  p.loader.read(p.id, 10, 1400)
  await flush()
  assert.equal(f.requests.length, 1)
  assert.ok(p.output[0][1].equals(data.slice(10, 1410)))
  hold = true
  p.loader.read(p.id, 1500000, 5)
  await flush()
  hold = false
  p.loader.read(p.id, 360000, 9)
  await flush()
  assert.equal(f.cancelled.length, 1)
  delayed.shift()()
  await flush()
  assert.equal(p.output[1][0], 360000)
  assert.deepEqual(p.results, [0, 0])
  hold = true
  p.loader.read(p.id, 1800000, 1)
  await flush()
  p.loader.close(p.id)
  delayed.shift()()
  await flush()
  assert.deepEqual(p.results, [0, 0])
  assert.deepEqual(p.errors, [])
  assert.equal(f.closed(), 1)
})

test('pause and app background cancel the active request, resume from the first unconsumed byte and leave manual pause intact', async () => {
  const data = new Uint8Array(2 * 1024 * 1024 + 5).map((_, i) => i % 191)
  let finish
  const f = fixture(req => {
    if (f.requests.length === 2) return new Promise(done => { finish = () => done(range(req, data)) })
    return range(req, data)
  })
  const p = mediaTarget(f, data.length)
  p.loader.read(p.id, 0, -1)
  await flush()
  assert.equal(f.requests.length, 2)
  const buffered = p.output.reduce((total, part) => total + part[1].length, 0)
  assert.ok(buffered > 0 && buffered < data.length)
  p.stream.suspend()
  p.stream.suspend()
  assert.equal(f.cancelled.length, 1)
  finish()
  await flush()
  assert.deepEqual(p.results, [])
  p.stream.resume()
  await flush()
  assert.equal(f.requests[2].headers.Range.split('-')[0], 'bytes=' + buffered)
  assert.deepEqual(p.results, [0])
  assert.equal(p.replies.length, 1)
  assert.ok(Buffer.concat(p.output.map(v => v[1])).equals(data))
  const pending = f.requests.length
  p.stream.suspend()
  p.loader.read(p.id, 122, 27)
  await flush()
  assert.equal(f.requests.length, pending)
  p.stream.close()
  p.stream.resume()
  await flush()
  assert.equal(f.requests.length, pending)
  assert.deepEqual(p.errors, [])
})

test('private playback never passes a manifest or its child URLs to AVPlayer', async () => {
  const data = new TextEncoder().encode('#EXTM3U\n#EXTINF:1,\nhttps://outside.example.test/track.ts\n')
  const f = fixture(req => range(req, data))
  const p = mediaTarget(f, data.length)
  p.loader.read(p.id, 0, -1)
  await flush()
  assert.equal(f.requests.length, 1)
  assert.equal(f.requests[0].url, title)
  assert.deepEqual(p.output, [])
  assert.deepEqual(p.results, [2])
  assert.equal(f.closed(), 1)
  assert.match(p.errors[0], /播放列表/)
})

// Exercise the document controller through the ArkUI lifecycle without
// evaluating its declarative build tree or handing anything to another app.
const ui = readFileSync(new URL('../entry/src/main/ets/media/Preview.ets', import.meta.url), 'utf8')
  .split('  build() {')[0].replace(/^import .+$/gm, '').replace(/^export /gm, '')
  .replace(/@Component\s+struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const documentClass = new Function('OnlineReader', 'previewError', 'fs', 'fileUri', 'util', 'filePreview',
  'pdfViewManager', 'pdfService', 'canIUse', stripTypeScriptTypes(formats + '\n' + ui, {mode:'transform'}) + '\nreturn DocumentPreview')

test('native Office, PDF and image preview paths are local, bounded and cleaned up, including password retry', async () => {
  for (const ext of ['docx', 'pdf', 'png']) {
    const bytes = Uint8Array.of(2, 3, 4, 7)
    const f = fixture(req => { req.destination(bytes.buffer); return {statusCode: 200, headers:{}} })
    const files = new Map(), viewed = []
    let loaded = false
    const Doc = documentClass(f.OnlineReader, f.previewError, {
      OpenMode: {}, async open(path) { return { fd: path } }, async close() {},
      async write(path, body) { files.set(path, new Uint8Array(body)); return body.byteLength },
      async unlink(path) { files.delete(path) }
    }, { getUriFromPath: path => 'file://' + path }, { generateRandomUUID: () => 'temporary-id' }, {
      async canPreview() { return true }, async openPreview(_ctx, file) { viewed.push(file.uri) }, async closePreview() {}
    }, { PdfController: class {
      async loadDocument(path, password) {
        assert.ok(!loaded)
        loaded = true
        viewed.push(path)
        return password === 'local' ? 0 : 1
      }
      releaseDocument() { loaded = false }
    } }, { ParseResult: { PARSE_SUCCESS: 0, PARSE_ERROR_PASSWORD: 1 } }, () => true)
    const doc = new Doc()
    doc.getUIContext = () => ({ getHostContext: () => ({ cacheDir: '/sandbox' }) })
    Object.assign(doc, { url: title, title: 'example.' + ext, cloud: true, headers: auth, bytes: bytes.length,
      refresh: async () => { throw new Error('unexpected refresh') } })
    doc.aboutToAppear()
    await doc.load()
    assert.equal(doc.loading, false)
    const path = '/sandbox/wenxi-preview-temporary-id.' + ext
    assert.deepEqual(files.get(path), bytes)
    if (ext === 'pdf') {
      assert.equal(doc.passwordRequired, true)
      doc.password = 'local'
      await doc.load(true)
      assert.equal(doc.password, '')
      assert.equal(doc.passwordRequired, false)
      assert.deepEqual(viewed, [path, path])
    } else if (ext === 'docx') assert.deepEqual(viewed, ['file://' + path])
    else assert.equal(doc.imagePath, 'file://' + path)
    assert.equal(doc.status, '')
    assert.equal(f.requests.length, 1)
    assert.equal(f.closed(), 1)
    doc.aboutToDisappear()
    await flush()
    assert.equal(files.size, 0)
  }
})

const fresh = { url: 'https://new.example.test/d?temporary=next', headers: { 'User-Agent': 'next' }, bytes: 4 }
function textPreview(f, refresh) {
  const Doc = documentClass(f.OnlineReader, f.previewError, {}, {},
    { TextDecoder: { create: () => ({ decodeToString: bytes => new TextDecoder().decode(bytes) }) } },
    {}, { PdfController: class {} }, {}, () => true)
  const doc = new Doc()
  Object.assign(doc, { title: 'notes.txt', url: title, headers: auth, bytes: 4, cloud: true, refresh })
  doc.aboutToAppear()
  return doc
}

test('only a manual preview retry renews a stale ticket once, without carrying headers to the new host', async () => {
  const f = fixture(req => req.url === title ? { statusCode: 403, headers: {} } :
    range(req, new TextEncoder().encode('next')))
  let renewals = 0
  const doc = textPreview(f, async current => {
    renewals++
    assert.ok(current())
    assert.equal(f.closed(), 1)
    return fresh
  })
  await doc.load()
  assert.equal(renewals, 0)
  assert.ok(doc.status)
  await Promise.all([doc.load(true), doc.load(true)])
  assert.equal(renewals, 1)
  assert.equal(doc.text, 'next')
  assert.equal(doc.status, '')
  assert.deepEqual(f.requests.map(r => r.url), [title, fresh.url])
  assert.deepEqual(f.requests[1].headers, { ...fresh.headers, 'Accept-Encoding': 'identity', Range: 'bytes=0-3' })
  assert.equal(f.closed(), 2)
  doc.aboutToDisappear()
})

test('preview renewal discards stale callbacks and never falls back to the original ticket on failure', async () => {
  for (const reason of ['background', 'leave', 'account', 'change', 'insecure', 'error']) {
    const f = fixture(() => ({ statusCode: 401, headers: {} }))
    let renewals = 0, accepted
    const doc = textPreview(f, async current => {
      renewals++
      if (reason === 'error') throw new Error(title)
      if (reason === 'insecure') return { ...fresh, url: 'http://new.example.test/object' }
      if (reason === 'change') return { ...fresh, bytes: 5 }
      if (reason === 'background') doc.lifecycle.onApplicationBackground()
      if (reason === 'leave') doc.aboutToDisappear()
      if (reason === 'account') doc.valid = () => false
      accepted = current()
      return fresh
    })
    await doc.load()
    await doc.load(true)
    assert.equal(renewals, 1, reason)
    if (['background', 'leave', 'account'].includes(reason)) assert.equal(accepted, false, reason)
    assert.equal(f.requests.length, 1, reason)
    if (!doc.disposed) assert.ok(doc.status, reason)
    assert.doesNotMatch(doc.status, /fixture|https:|cookie/i)
  }
})

const playerSource = readFileSync(new URL('../entry/src/main/ets/media/MediaPanel.ets', import.meta.url), 'utf8')
  .split('  @Builder')[0].replace(/^import [^']*'[^']*'\s*$/gm, '').replace(/^export \{ MediaItem \}/m, '')
  .replace(/@Component\s+export struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const playback = readFileSync(new URL('../entry/src/main/ets/media/PlaybackModel.ts', import.meta.url), 'utf8')
  .replace(/^export /gm, '')
const playerClass = new Function('media', 'deviceInfo', 'Scroller', 'XComponentController', 'CloudPlayback',
  'OnlineReader', 'privateSource', 'previewError', 'online',
  stripTypeScriptTypes([formats, playback, playerSource].join('\n'), { mode: 'transform' }) + '\nreturn MediaPanel')

function playerFixture(f) {
  const actions = []
  const Panel = playerClass({
    PlaybackSpeed: {}, async createAVPlayer() {
      return {
        duration: 120000, on() {}, seek(ms) { actions.push(ms) }, async play() { actions.push('play') },
        async release() { actions.push('release') }, async setMediaSource(source) { this.source = source }
      }
    }
  }, { sdkApiVersion: 26 }, class {}, class {}, f.CloudPlayback, f.OnlineReader, f.privateSource,
  f.previewError, url => /^https?:/.test(url))
  const p = new Panel()
  Object.assign(p, { title: 'clip.mp4', url: title, cloud: true, bytes: 4, headers: auth,
    readTracks() {}, bindSession() {}, showHint() {} })
  return { p, actions }
}

test('cloud playback retries with a new reader and restores this session after a failed renewal', async () => {
  const f = fixture(req => req.url === title ? { statusCode: 403, headers: {} } :
    range(req, Uint8Array.of(1, 2, 3, 4)))
  const { p, actions } = playerFixture(f)
  let renewals = 0
  p.refresh = async current => {
    if (++renewals === 1) throw new Error(title)
    assert.ok(current())
    return fresh
  }
  const read = async () => {
    const { url, loader } = p.player.source
    const id = loader.open({ url, respondHeader() {}, respondData: () => 4, finishLoading() {} })
    loader.read(id, 0, 4)
    await flush()
  }
  await p.load(title, p.title)
  p.ready = true
  p.playhead = 37000
  await read()
  assert.equal(renewals, 0)
  assert.ok(p.error)
  assert.equal(f.closed(), 1)
  await Promise.all([p.load(title, p.title, true), p.load(title, p.title, true)])
  assert.equal(renewals, 1)
  assert.deepEqual(actions, ['release'])
  assert.ok(p.error)
  assert.doesNotMatch(p.error, /https:|fixture|cookie/i)
  await p.load(title, p.title, true)
  assert.equal(renewals, 2)
  assert.equal(p.error, '')
  await read()
  assert.deepEqual(f.requests.map(r => r.url), [title, fresh.url])
  assert.equal(f.requests[1].headers.Cookie, undefined)
  await p.onState(p.player, 'prepared', p.generation)
  assert.deepEqual(actions, ['release', 37000, 'play'])
  await p.release()
  assert.equal(f.closed(), 2)
})

test('leaving playback, changing account or hiding the app during renewal discards the new ticket', async () => {
  for (const reason of ['leave', 'account', 'background']) {
    const f = fixture()
    const { p, actions } = playerFixture(f)
    let finish, current
    p.error = 'failed'
    p.refresh = valid => new Promise(resolve => { current = valid; finish = resolve })
    const pending = p.load(title, p.title, true)
    await flush()
    assert.ok(current())
    if (reason === 'leave') p.aboutToDisappear()
    if (reason === 'account') p.checkAccount = () => false
    if (reason === 'background') p.lifecycle.onApplicationBackground()
    finish(fresh)
    await pending
    assert.equal(current(), false)
    assert.equal(p.player, undefined)
    assert.equal(p.stream, undefined)
    assert.equal(f.requests.length, 0)
    assert.deepEqual(actions, [])
  }
})

test('public playback and cloud files without a resolver retain their original retry route', async () => {
  const f = fixture()
  const { p } = playerFixture(f)
  p.error = 'failed'
  await p.load(title, p.title, true)
  assert.ok(p.player.source.loader)
  p.cloud = false
  p.headers = {}
  p.error = 'failed'
  p.refresh = async () => { throw new Error('unexpected renewal') }
  const direct = 'https://public.example.test/movie.mp4'
  await p.load(direct, p.title, true)
  assert.equal(p.player.url, direct)
  await p.release()
})

test('a different ETag, bad offsets and denial never reach the media decoder', async () => {
  const data = new Uint8Array(2 * 1024 * 1024 + 5)
  for (const mode of ['etag','offset','denied']) {
    let calls = 0
    const f = fixture(req => {
      if (!calls++) return range(req, data)
      if (mode === 'denied') return { statusCode: 401, headers: {} }
      const block = range(req, data, mode === 'etag' ? '"second"' : '"first"')
      if (mode === 'offset') block.headers['Content-Range'] = ['bytes 0-10/20']
      return block
    })
    const p = mediaTarget(f, data.length)
    p.loader.read(p.id, 0, 3)
    await flush()
    p.loader.read(p.id, 1700000, 6)
    await flush()
    assert.deepEqual(p.results, [0, mode === 'denied' ? 4 : 2])
    assert.equal(p.output.length, 1)
    assert.equal(p.errors.length, 1)
    assert.doesNotMatch(p.errors[0], /fixture|https:|cookie/i)
    p.stream.close()
  }
})
