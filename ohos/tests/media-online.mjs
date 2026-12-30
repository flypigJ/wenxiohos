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

function mediaTarget(f, total, accept, valid, headers = auth, download) {
  const errors = [], replies = [], results = [], output = []
  const stream = new f.CloudPlayback(title, headers, total, 'mp4', error => errors.push(error), valid, download)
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
    ['network', 429, {}, 0],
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

const transferCode = ['RangeCheckpoint.ts', 'PlaybackWindow.ets']
  .map(name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8'))
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const queueReader = new Function('fs', stripTypeScriptTypes(transferCode, {mode:'transform'}) +
  '\nreturn {VerifiedRanges, PlaybackWindow, PROBE_SIZE, BLOCK_SIZE}')

test('a split first request or initial seek never sends a queued playlist or error page to AVPlayer', async () => {
  for (const [text, start, fragment] of [
    ['#EXTM3U\nhttps://a.test/c.ts\n', 0, 256],
    ['#EXTM3U\nhttps://a.test/c.ts\n', 4, 2],
    ['<?xml version="1.0"?><MPD></MPD>', 512, 256],
    ['\uFEFF  <!DOCTYPE html><html>login</html>', 300, 3],
    ['  {"error":"login"}', 5, 256],
    ['\n[{"status":403}]', 0, 256]
  ]) {
    const f = fixture()
    const input = new TextEncoder().encode(text)
    const reads = []
    const {VerifiedRanges, PlaybackWindow, PROBE_SIZE, BLOCK_SIZE} = queueReader({
      OpenMode:{READ_ONLY:0}, async open(){return {fd:1}}, async close(){},
      async read(fd, target, {offset,length}) {
        reads.push([offset,length])
        new Uint8Array(target).set(input.subarray(offset, offset+length))
        return length
      }
    })
    const verified = new VerifiedRanges()
    verified.add(-1)
    const total = start >= 256 ? PROBE_SIZE : input.length
    const window = new PlaybackWindow('fixture.mp4', total, verified, BLOCK_SIZE, PROBE_SIZE, () => true, () => false)
    const p = mediaTarget(f, total, undefined, undefined, {}, {
      bytes: total, valid: window.valid,
      read: (offset,length,current) => window.read(offset, Math.min(length,fragment), current)
    })
    p.loader.read(p.id, start, 4)
    await flush()
    if (!start) {
      p.loader.read(p.id, 4, total-4)
      await flush()
    }
    assert.deepEqual(p.output, [])
    assert.deepEqual(p.replies, [])
    assert.deepEqual(p.results, [2])
    assert.equal(p.errors.length, 1)
    assert.equal(reads[0][0], 0)
    assert.equal(reads.at(-1)[0]+reads.at(-1)[1], Math.min(total,256))
    assert.equal(f.options.length, 0)
    p.stream.close()
  }
})

test('download playback reads only verified queue bytes, including short blocks and seeks at EOF', async () => {
  const f = fixture()
  const data = Uint8Array.of(2, 3, 4, 8, 9, 10, 42, 48)
  const reads = []
  const download = {
    bytes: data.length, valid: () => true,
    async read(offset, length, current) {
      assert.ok(current())
      reads.push([offset, length])
      return data.slice(offset, offset + Math.min(2, length)).buffer
    }
  }
  const p = mediaTarget(f, data.length, () => 1, undefined, auth, download)
  p.loader.read(p.id, 2, 3)
  assert.deepEqual(reads, [])
  await flush()
  p.loader.read(p.id, 6, -1)
  await flush()
  p.loader.read(p.id, 7, 512)
  await flush()
  p.loader.read(p.id, 8, -1)
  await flush()
  assert.deepEqual(reads, [[0,8],[2,6],[4,4],[6,2]])
  assert.deepEqual(p.replies.map(h => h['Content-Range']), ['bytes 2-4/8', 'bytes 6-7/8', 'bytes 7-7/8'])
  assert.deepEqual(p.results, [0, 0, 0, 0])
  assert.deepEqual(p.output.map(([offset, data]) => [offset, ...data]), [[2,4],[3,8],[4,9],[6,42],[7,48],[7,48]])
  assert.deepEqual(p.errors, [])
  assert.equal(f.options.length, 0)
  p.stream.close()
})

test('a valid tail seek inspects one prefix, then a backward seek crosses that boundary without replaying bytes', async () => {
  const f = fixture()
  const data = new Uint8Array(512).map((_,i) => i % 241)
  const reads = []
  let active = true
  const download = {
    bytes: data.length, valid: () => active,
    async read(offset,length,current) {
      assert.ok(current())
      reads.push([offset,length])
      return data.slice(offset,offset + Math.min(length, 103)).buffer
    }
  }
  const p = mediaTarget(f, data.length, undefined, undefined, {}, download)
  p.loader.read(p.id, 500, -1)
  await flush()
  p.loader.read(p.id, 250, 15)
  await flush()
  assert.deepEqual(reads, [[0,256],[103,153],[206,50],[500,12],[256,9]])
  assert.deepEqual(p.replies.map(h => h['Content-Range']), ['bytes 500-511/512','bytes 250-264/512'])
  assert.deepEqual(p.output.map(([offset]) => offset), [500,250,256])
  assert.ok(Buffer.concat(p.output.map(row => row[1])).equals(Buffer.concat([data.slice(500),data.slice(250,265)])))
  active = false
  p.loader.read(p.id, 1, 4)
  await flush()
  assert.deepEqual(p.results, [0,0])
  assert.equal(p.output.length, 3)
  assert.equal(f.options.length, 0)
  p.stream.close()
})

test('pending download reads lose their authority on seek, suspend, release, close or account change', async () => {
  for (const reason of ['seek', 'suspend', 'release', 'close', 'account']) {
    const f = fixture()
    const waiting = []
    let valid = true
    const download = { bytes: 9, valid: () => valid, read: (offset, length, current) =>
      new Promise(resolve => waiting.push({ offset, length, current, resolve })) }
    const p = mediaTarget(f, 9, undefined, undefined, {}, download)
    p.loader.read(p.id, 1, 3)
    await flush()
    assert.ok(waiting[0].current())
    if (reason === 'seek') p.loader.read(p.id, 8, 6)
    if (reason === 'suspend') p.stream.suspend()
    if (reason === 'release') p.loader.close(p.id)
    if (reason === 'close') p.stream.close()
    if (reason === 'account') valid = false
    assert.equal(waiting[0].current(), false)
    waiting[0].resolve(Uint8Array.of(99, 99, 99).buffer)
    await flush()
    assert.deepEqual([p.output, p.replies, p.errors, p.results], [[], [], [], []])
    if (reason === 'suspend') p.stream.resume()
    await flush()
    if (reason === 'seek' || reason === 'suspend') {
      const next = waiting[1]
      assert.equal(next.offset, 0)
      assert.equal(next.length, 9)
      next.resolve(new Uint8Array(next.length).buffer)
      await flush()
      assert.deepEqual(p.results, [0])
      assert.deepEqual(p.output.map(row => row[0]), [reason === 'seek' ? 8 : 1])
      assert.equal(next.current(), false)
    }
    p.stream.close()
    assert.equal(f.options.length, 0)
  }
})

test('invalid or mismatched download results never enter the player or trigger any network session', async () => {
  for (const reason of ['empty', 'excess', 'changed', 'cancelled', 'manifest', 'unexpected']) {
    const f = fixture()
    const download = {
      bytes: 14, valid: () => true,
      async read() {
        if (reason === 'empty') return new ArrayBuffer(0)
        if (reason === 'excess') return new ArrayBuffer(15)
        if (reason === 'manifest') return new TextEncoder().encode('#EXTM3U\n').buffer
        throw new Error(reason === 'unexpected' ? '/data/fixture/file.mp4' : reason)
      }
    }
    const p = mediaTarget(f, 14, undefined, undefined, {}, download)
    p.loader.read(p.id, 0, -1)
    await flush()
    assert.deepEqual(p.output, [])
    assert.deepEqual(p.results, [2])
    assert.equal(p.errors.length, 1)
    assert.doesNotMatch(p.errors[0], /fixture|https:|网络|网盘|cookie/i)
    assert.equal(f.options.length, 0)
    p.stream.close()
  }
})

test('each queued media delegate serves only its own object and rejects playlists or an inconsistent length', async () => {
  const f = fixture()
  const errors = []
  const download = { bytes: 64, valid: () => true, async read() { assert.fail('unexpected read') } }
  const create = (size, ext) => new f.CloudPlayback('/data/fixture/final.mp4', {}, size, ext,
    (message, retry) => errors.push([message, retry]), undefined, download)
  const old = create(64, 'mp4').source()
  const next = create(64, 'mp4').source()
  assert.equal(next.loader.open({url: old.url}), -1)
  assert.equal(old.loader.open({url: next.url}), -1)
  assert.deepEqual(errors, [])
  for (const [size, ext] of [[63, 'mp4'], [0, 'mp4'], [64, 'm3u8'], [64, 'txt']]) {
    const {url, loader} = create(size, ext).source()
    assert.equal(loader.open({url}), -1)
    assert.equal(errors.at(-1)[1], false)
  }
  assert.equal(f.options.length, 0)
})

// Exercise the document controller through the ArkUI lifecycle without
// evaluating its declarative build tree or handing anything to another app.
const ui = readFileSync(new URL('../entry/src/main/ets/media/Preview.ets', import.meta.url), 'utf8')
  .split('  build() {')[0].replace(/^import .+$/gm, '').replace(/^export /gm, '')
  .replace(/@Component\s+struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const documentClass = new Function('OnlineReader', 'previewError', 'fs', 'fileUri', 'util', 'filePreview',
  'pdfViewManager', 'pdfService', 'canIUse', stripTypeScriptTypes(formats + '\nconst displaySize=bytes=>String(bytes)\n' + ui, {mode:'transform'}) + '\nreturn DocumentPreview')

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
  .split(/  @(?:Local)?Builder/)[0].replace(/^import [^']*'[^']*'\s*$/gm, '').replace(/^export \{ MediaItem \}/m, '')
  .replace(/@Component\s+export struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const playback = ['PlaybackModel.ts', 'purapily/services/PlaybackSeek.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/media/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm, '')).join('\n')
const sidecarCode = readFileSync(new URL('../entry/src/main/ets/media/FolderCaptions.ets', import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const playerClass = new Function('media', 'deviceInfo', 'Scroller', 'XComponentController', 'CloudPlayback',
  'OnlineReader', 'privateSource', 'previewError', 'online', 'window', 'decodeBytes',
  stripTypeScriptTypes([formats, playback, sidecarCode, playerSource].join('\n'), { mode: 'transform' }) + '\nreturn MediaPanel')

function playerFixture(f) {
  const actions = []
  const Panel = playerClass({
    PlaybackSpeed: {}, SeekMode: { SEEK_CLOSEST: 2 },
    BufferingInfoType: { BUFFERING_START: 1, BUFFERING_END: 2, CACHED_DURATION: 4 },
    async createAVPlayer() {
      return {
        duration: 120000, events: {}, on(type,cb) {this.events[type]=cb}, seek(ms) { actions.push(ms) }, async play() { actions.push('play') },
        async release() { actions.push('release') }, async setMediaSource(source) { this.source = source }
      }
    }
  }, { sdkApiVersion: 26 }, class {}, class {}, f.CloudPlayback, f.OnlineReader, f.privateSource,
    f.previewError, url => /^https?:/.test(url), { getLastWindow: async () => ({setWindowKeepScreenOn: async () => {}}) },
  data => new TextDecoder().decode(data))
  const p = new Panel()
  Object.assign(p, { title: 'clip.mp4', url: title, cloud: true, bytes: 4, headers: auth,
    readTracks() {}, bindSession() {}, showHint() {} })
  return { p, actions }
}

test('in-progress download stays in one private player and manual retry resumes the failed seek', async () => {
  const f = fixture()
  const {p, actions} = playerFixture(f)
  const bytes = Uint8Array.of(5, 6, 7, 8)
  let attempts = 0
  const download = {
    bytes: bytes.length, valid: () => true,
    async read(offset, length, current) {
      assert.ok(current())
      if (++attempts < 3) throw new Error('buffering')
      return bytes.slice(offset, offset + length).buffer
    }
  }
  const path = '/data/fixture/final.mp4'
  Object.assign(p, { url: path, download, headers: {}, valid: download.valid,
    playlist: [{url: path}, {url: '/data/fixture/other.mp4'}],
    refresh: async () => { assert.fail('never request network playback') } })
  const read = async () => {
    const {url, loader} = p.player.source
    assert.doesNotMatch(url, /fixture|final/)
    assert.equal(p.player.url, undefined)
    assert.equal(p.player.fdSrc, undefined)
    const id = loader.open({url, respondHeader() {}, respondData: (_, __, data) => data.byteLength, finishLoading() {}})
    loader.read(id, 0, 4)
    await flush()
  }
  await p.load(path, p.title)
  assert.equal(p.protectedMedia(), true)
  assert.equal(p.hasEpisodes(), false)
  assert.equal(p.progressKey(), 'private-media')
  p.ready = true
  p.playhead = 41500
  await read()
  assert.match(p.error, /下载尚未到达此处/)
  await p.load(path, p.title, true)
  await read()
  assert.match(p.error, /下载尚未到达此处/)
  await p.load(path, p.title, true)
  await read()
  assert.equal(p.error, '')
  await p.onState(p.player, 'prepared', p.generation)
  assert.deepEqual(actions, ['release', 'release', 41500, 'play'])
  assert.equal(f.options.length, 0)
  await p.release()
})

test('a changed queue item cannot be retried as a different file or opened by a stale component', async () => {
  const f = fixture()
  const {p, actions} = playerFixture(f)
  const path = '/data/fixture/final.mp4'
  const download = { bytes: 4, valid: () => true, async read() { throw new Error('changed') } }
  let closed = 0
  Object.assign(p, { url: path, headers: {}, download, valid: download.valid,
    onClose() { closed++ }, context: () => ({getApplicationContext: () => ({on() {}, off() {}})}) })
  try {
    p.aboutToAppear()
    await p.load(path, p.title)
    const {url, loader} = p.player.source
    const id = loader.open({url, finishLoading() {}})
    loader.read(id, 0, 4)
    await flush()
    assert.match(p.error, /已变化/)
    assert.equal(p.retryAllowed, false)
    await p.load(path, p.title, true)
    assert.deepEqual(actions, [])
    p.url = '/data/fixture/other.mp4'
    assert.equal(p.authorized(), false)
    assert.equal(closed, 1)
    assert.deepEqual(actions, ['release'])
    assert.equal(f.options.length, 0)
  } finally {
    p.aboutToDisappear()
  }
})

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

async function openFolderPlayer(f, resolvers, subtitles = () => []) {
  const {p} = playerFixture(f)
  p.context = () => ({ getApplicationContext: () => ({on(){},off(){}}) })
  const items = resolvers.map((_,index) => ({title:'第'+(index+1)+'集.mp4', url:''}))
  p.title = items[0].title
  p.playlist = items
  p.folder = {
    items, initial:0, subtitles,
    episode: i => items[i] && ({title:items[i].title, bytes:i+4, refresh:resolvers[i]})
  }
  p.refresh = resolvers[0]
  p.aboutToAppear()
  await p.load(p.url,p.title)
  p.ready = true
  return p
}

test('private folder episode changes resolve one fresh ticket at a time, not the initial headers or seek', async () => {
  const f = fixture(req => range(req,Uint8Array.of(1,2,3,4,5)))
  const calls = []
  const p = await openFolderPlayer(f, [
    async () => { calls.push(0); return fresh },
    async () => { calls.push(1); return {...fresh,bytes:5} }
  ])
  try {
    assert.ok(p.hasEpisodes())
    assert.deepEqual(calls,[])
    p.playhead = 40000
    p.chooseEpisode(1)
    await flush()
    assert.equal(p.protectedMedia(),true)
    assert.equal(p.progressKey(),'private-media')
    assert.equal(p.currentTitle,'第2集.mp4')
    assert.equal(p.currentUrl,'')
    assert.equal(p.retryAt,0)
    assert.equal(p.player.url,undefined)
    const {url,loader} = p.player.source
    const id = loader.open({url,respondHeader(){},respondData:()=>5,finishLoading(){}})
    loader.read(id,0,5)
    await flush()
    assert.deepEqual(calls,[1])
    assert.deepEqual(f.requests.map(row => row.url), [fresh.url])
    assert.equal(f.requests[0].headers.Cookie,undefined)
    p.error = 'retry'
    p.playhead = 20000
    await p.load(p.currentUrl,p.currentTitle,true)
    assert.equal(p.retryAt,20000)
    p.chooseEpisode(0)
    await flush()
    assert.deepEqual(calls,[1,1,0])
    assert.equal(p.retryAt,0)
  } finally { p.aboutToDisappear() }
})

test('auto-next is opt-in and cannot revive a superseded or revoked cloud source',async()=>{
  for (const mode of ['skip','account','hide','leave']) {
    let current, finish, cancelled=0
    const f = fixture()
    const p = await openFolderPlayer(f,[async()=>fresh,
      (valid,register) => new Promise(resolve => {
        current=valid; finish=resolve; register(()=>cancelled++)
      }),async()=>({...fresh,bytes:6})])
    try {
      p.finish()
      assert.equal(p.currentIndex,0)
      p.autoNext=true
      p.finish()
      await flush()
      assert.equal(p.currentIndex,1)
      assert.ok(current())
      if (mode==='skip') p.chooseEpisode(2)
      if (mode==='leave') p.aboutToDisappear()
      if (mode==='account') {p.checkAccount=()=>false; p.authorized()}
      if (mode==='hide') p.lifecycle.onApplicationBackground()
      assert.equal(cancelled,1)
      assert.equal(current(),false)
      finish({...fresh,bytes:5})
      await flush()
      assert.equal(p.currentIndex,mode==='skip'?2:1)
      assert.equal(!!p.player,mode==='skip')
      assert.equal(f.requests.length,0)
    } finally { if (!p.gone) p.aboutToDisappear() }
  }
})

test('episode subtitles are lazy, per episode and superseded on switching or dismissing',async()=>{
  const content = new TextEncoder().encode('1\n00:00:01,000 --> 00:00:05,000\n文字\n')
  const f = fixture(req=>{
    req.destination(content.buffer)
    return {statusCode:200,headers:{'Content-Type':'application/x-subrip','Content-Length':String(content.length)}}
  })
  let finish, stopped=0
  const zh = {title:'第1集.zh.srt',bytes:content.length,refresh:async()=>({...fresh,bytes:content.length})}
  const late = {title:'第1集.en.srt',bytes:content.length,refresh:(_,cancel)=>new Promise(resolve=>{
    finish=resolve; cancel(()=>stopped++)
  })}
  const p = await openFolderPlayer(f,[async()=>fresh,async()=>({...fresh,bytes:5})],i=>i===0?[zh,late]:[])
  try {
    assert.deepEqual(p.sidecarNames,[zh.title,late.title])
    assert.equal(f.requests.length,0)
    p.playhead=1500
    await p.chooseSidecar(0)
    assert.equal(p.caption,'文字')
    assert.equal(p.sidecar,0)
    assert.equal(f.requests.length,1)
    assert.equal(f.requests[0].headers.Cookie,undefined)
    const pending=p.chooseSidecar(1)
    assert.equal(p.loadingCaption,1)
    p.chooseEpisode(1)
    assert.equal(p.loadingCaption,-1)
    finish({...fresh,bytes:content.length})
    await pending
    assert.equal(stopped,1)
    assert.equal(p.caption,'')
    assert.equal(p.sidecar,-1)
    assert.deepEqual(p.sidecarNames,[])
    assert.equal(f.requests.length,1)
  } finally { p.aboutToDisappear() }
})

test('rapid episode switches wait for both the previous player and its session, then load only the last choice', async () => {
  for (const stalled of ['session','player']) {
    const actions = []
    const p = await openFolderPlayer(fixture(), [
      async () => fresh,
      async () => { actions.push('second'); return {...fresh,bytes:5} },
      async () => { actions.push('third'); return {...fresh,bytes:6} }
    ])
    let finish
    const done = new Promise(resolve => { finish = resolve })
    try {
      p.session = {async destroy() { actions.push('session'); if (stalled === 'session') await done }}
      p.player.release = async () => { actions.push('player'); if (stalled === 'player') await done }
      p.chooseEpisode(1)
      await flush()
      p.chooseEpisode(2)
      await flush()
      assert.deepEqual([...actions].sort(),['player','session'],stalled)
      assert.equal(p.player,undefined)
      finish()
      await flush()
      assert.equal(actions.at(-1),'third')
      assert.equal(p.currentIndex,2)
      assert.ok(p.player.source)
    } finally { finish(); p.aboutToDisappear() }
  }
})

test('background during episode resolution restarts once with a new grant and ignores late callbacks', async () => {
  for (const mode of ['reject','late','resolve','revoke']) {
    let stop, oldValid, attempts=0, cancels=0
    const p = await openFolderPlayer(fixture(), [async()=>fresh, async (valid,register) => {
      attempts++
      if (attempts > 1) return {...fresh,bytes:5}
      oldValid=valid
      return new Promise((resolve,reject)=>{
        stop=()=>mode==='resolve' ? resolve({...fresh,bytes:5}) : reject(new Error('cancelled'))
        register(()=>{cancels++; if(mode==='reject') stop()})
      })
    }])
    try {
      p.chooseEpisode(1)
      await flush()
      p.lifecycle.onApplicationBackground()
      p.lifecycle.onApplicationBackground()
      await flush()
      assert.equal(cancels,1)
      assert.equal(p.error,'')
      assert.equal(p.player,undefined)
      if (mode==='revoke') p.checkAccount=()=>false
      p.lifecycle.onApplicationForeground()
      p.lifecycle.onApplicationForeground()
      await flush()
      assert.equal(oldValid(),false,mode)
      const next=p.player
      stop()
      await flush()
      assert.equal(p.player,next)
      assert.equal(p.error,'')
      assert.equal(attempts,mode==='revoke'?1:2)
      assert.equal(!!next,mode!=='revoke')
      assert.equal(p.currentIndex,1)
    } finally {p.aboutToDisappear()}
  }
})

test('manual retry interrupted before ticket lookup resumes the same private seek when foregrounded', async () => {
  const {p,actions} = playerFixture(fixture())
  await p.load(p.url,p.title)
  let count = 0
  p.refresh = async () => { count++; return fresh }
  p.error = 'retry'
  p.playhead = 23000
  const pending = p.load(p.url,p.title,true)
  p.lifecycle.onApplicationBackground()
  await pending
  assert.equal(count,0)
  assert.equal(p.error,'')
  p.lifecycle.onApplicationForeground()
  await flush()
  assert.equal(count,1)
  await p.onState(p.player,'prepared',p.generation)
  assert.deepEqual(actions,['release',23000,'play'])
  p.aboutToDisappear()
})

test('large remote PDFs wait for an explicit download, follow the exact queue receipt and use the local path for passwords',async()=>{
  for(const outcome of ['done','back','background','removed','paused','failed','changed']){
    const f=fixture(()=>assert.fail('a large file must not be read as one response'))
    const calls=[]
    const Doc=documentClass(f.OnlineReader,f.previewError,{}, {}, {}, {},{
      PdfController:class{
        async loadDocument(path,password){
          calls.push([path,password])
          return password==='valid'?0:1
        }
        releaseDocument(){}
      }
    },{ParseResult:{PARSE_SUCCESS:0,PARSE_ERROR_PASSWORD:1}},()=>true)
    const doc=new Doc()
    const total=50*1024*1024
    let progress={state:'running',received:1024,total}
    let adds=0
    Object.assign(doc,{url:title,title:'report.pdf',headers:auth,cloud:true,bytes:total,canDownload:true,
      onOriginal:async receipt=>{adds++;receipt.read=()=>progress;doc.added=true}})
    doc.aboutToAppear()
    await doc.load()
    assert.equal(doc.nextAction,'open')
    assert.match(doc.status,/需先下载完整文件/)
    assert.ok(doc.status.includes(String(total)))
    assert.equal(adds,0)
    await doc.save(true)
    assert.equal(doc.progress,1024)
    assert.ok(doc.following)
    await doc.save(true)
    assert.equal(adds,1)
    if(outcome==='back')doc.aboutToDisappear()
    if(outcome==='background')doc.lifecycle.onApplicationBackground()
    const local='/sandbox/downloads/selected.pdf'
    progress=outcome==='removed'?undefined:['paused','failed'].includes(outcome)?
      {state:outcome,total,received:1024}:{state:'ready',path:local,total,received:total}
    doc.follow()
    await flush()
    if(outcome==='background'){
      assert.deepEqual(calls,[])
      doc.lifecycle.onApplicationForeground()
      await flush()
    }
    if(['done','background','changed'].includes(outcome)){
      assert.ok(doc.passwordRequired)
      assert.equal(doc.pdfReady,false)
      assert.deepEqual(calls,[[local,'']])
      if(outcome==='changed')progress=undefined
      doc.password='valid'
      await doc.load()
      if(outcome==='changed'){
        assert.equal(calls.length,1)
        assert.equal(doc.nextAction,'close')
        assert.equal(doc.password,'')
        assert.equal(doc.passwordRequired,false)
      }else{
        assert.deepEqual(calls,[[local,''],[local,'valid']])
        assert.equal(doc.password,'')
        assert.equal(doc.pdfReady,true)
      }
    }else{
      assert.deepEqual(calls,[])
      if(outcome!=='back')assert.equal(doc.nextAction,'close')
    }
    assert.equal(adds,1)
    assert.equal(f.requests.length,0)
    if(outcome!=='back')doc.aboutToDisappear()
  }
})

test('renewed document tickets are released on success, rejection and abandoned preview',async()=>{
  for(const outcome of ['ok','failed','back']){
    const f=fixture(req=>outcome==='failed'?{statusCode:403,headers:{}}:range(req,new TextEncoder().encode('next')))
    let releases=0
    const doc=textPreview(f,async()=>{
      if(outcome==='back')doc.aboutToDisappear()
      return {...fresh,release:()=>{releases++}}
    })
    await doc.load(true)
    assert.equal(releases,1)
    assert.equal(f.requests.length,outcome==='back'?0:1)
    if(outcome!=='back')doc.aboutToDisappear()
    assert.equal(releases,1)
  }
})

test('metadata-only preview does not start a write on entry, nor accept a stale path on encrypted document retry',async()=>{
  const f=fixture(()=>assert.fail('a metadata page never requires a cloud fetch'))
  const opened=[]
  let current
  const Doc=documentClass(f.OnlineReader,f.previewError,{}, {}, {}, {},{PdfController:class{
    async loadDocument(path){opened.push(path);return 1}
    releaseDocument(){}
  }},{ParseResult:{PARSE_SUCCESS:0,PARSE_ERROR_PASSWORD:1}},()=>true)
  const total=45*1024*1024,path='/sandbox/selected.pdf'
  const info=new Doc()
  Object.assign(info,{title:'report.pdf',url:'',bytes:total,cloud:true,document:{},canDownload:true,
    onOriginal:async()=>assert.fail('no implicit download')})
  info.aboutToAppear()
  await info.load()
  assert.equal(info.nextAction,'open')
  assert.equal(info.following,false)
  info.aboutToDisappear()
  const reopened=new Doc()
  current={state:'ready',total,received:total,path}
  Object.assign(reopened,{title:'report.pdf',url:'',bytes:total,cloud:true,document:{read:()=>current}})
  reopened.aboutToAppear()
  assert.ok(reopened.following)
  reopened.follow()
  await flush()
  assert.deepEqual(opened,[path])
  assert.equal(reopened.passwordRequired,true)
  current=undefined
  reopened.password='local'
  await reopened.load()
  assert.equal(reopened.password,'')
  assert.equal(reopened.passwordRequired,false)
  assert.equal(reopened.nextAction,'close')
  assert.deepEqual(opened,[path])
  reopened.aboutToDisappear()
  assert.equal(f.requests.length,0)
})

test('a document reopened during a queue commit waits for its receipt or stops on rollback',async()=>{
  for (const committed of [false,true]) {
    const f=fixture(()=>assert.fail('never reacquire the link'))
    const opened=[]
    const Doc=documentClass(f.OnlineReader,f.previewError,{}, {}, {}, {},{PdfController:class{
      async loadDocument(path){opened.push(path);return 0}
      releaseDocument(){}
    }},{ParseResult:{PARSE_SUCCESS:0}},()=>true)
    const receipt={pending:true},doc=new Doc(),path='/sandbox/selected.pdf'
    Object.assign(doc,{url:'',title:'report.pdf',cloud:true,document:receipt})
    doc.aboutToAppear()
    doc.follow()
    assert.ok(doc.following)
    assert.deepEqual(opened,[])
    if(committed)receipt.read=()=>({state:'ready',path,total:12,received:12})
    receipt.pending=false
    doc.follow()
    await flush()
    assert.equal(doc.following,false)
    assert.deepEqual(opened,committed?[path]:[])
    if(!committed)assert.equal(doc.nextAction,'close')
    doc.aboutToDisappear()
  }
})

test('eight alternating decoder reads reuse the same two verified ranges for one media source',async()=>{
  const mib = 1024 * 1024
  const data = new Uint8Array(Buffer.alloc(3*mib, source).buffer)
  let transferred=0
  const f=fixture(req=>{
    const response=range(req,data)
    transferred+=Number(response.headers['content-length'])
    return response
  })
  const p=mediaTarget(f,data.length)
  for(let step=0; step<4; step++){
    for (const offset of [0, 1.5*mib]) {
      const at=offset+step*4096
      p.loader.read(p.id,at,4096)
      await flush()
      assert.deepEqual(p.output.at(-1),[at,Buffer.from(data.subarray(at,at+4096))])
    }
  }
  assert.equal(p.results.length,8)
  assert.deepEqual(p.errors,[])
  p.stream.close()
  assert.deepEqual({requests:f.requests.length,transferred},{requests:2,transferred:1.25*mib})
})

test('only strong versions share recent blocks between decoder handles, and each playback expires its own data',async()=>{
  const data = new Uint8Array(Buffer.alloc(6*1024*1024,source).buffer)
  for(const version of ['"one"','W/"weak"','', 'time']){
    const f=fixture(req=>{
      const reply=range(req,data,version)
      if (version==='time')reply.headers['last-modified']='Wed, 13 Jan 2021 00:00:00 GMT'
      return reply
    })
    const p=mediaTarget(f,data.byteLength)
    p.loader.read(p.id,0,2)
    await flush()
    p.loader.close(p.id)
    const seen=[]
    const next=p.loader.open({url:p.stream.local,
      respondHeader(){},respondData(_,pos,chunk){seen.push([pos,Buffer.from(chunk)]);return chunk.byteLength},
      finishLoading(_,status){assert.equal(status,0)}})
    p.loader.read(next,100,5)
    await flush()
    assert.deepEqual(seen,[[100,Buffer.from(data.subarray(100,105))]])
    assert.equal(f.requests.length,version==='"one"'?1:2)
    p.stream.close()
    const renewed=mediaTarget(f,data.byteLength)
    renewed.loader.read(renewed.id,0,16)
    await flush()
    assert.equal(f.requests.length,version==='"one"'?2:3)
    renewed.stream.close()
  }
})

test('oldest ranges are evicted after four distinct regions but a revisited region stays hot',async()=>{
  const mib=1024*1024
  const data=new Uint8Array(Buffer.alloc(6*mib,source).buffer)
  const f=fixture(req=>range(req,data))
  const p=mediaTarget(f,data.length)
  for(const region of [0,1,2,3,0,4,0,1]){
    p.loader.read(p.id,region*mib,4)
    await flush()
  }
  assert.deepEqual(f.requests.map(req=>Number(req.headers.Range.slice(6).split('-')[0])/mib),[0,1,2,3,4,1])
  assert.equal(p.output.length,8)
  p.stream.close()
})

test('revocation inside the header or data callback stops before any further decoded data',async()=>{
  for(const when of ['head','data']){
    const data=new Uint8Array(Buffer.alloc(300000,source).buffer)
    const f=fixture(req=>range(req,data))
    let active=true
    const p=mediaTarget(f,data.length,undefined,()=>active)
    p.loader.read(p.id,0,2)
    await flush()
    let delivered=0,exit=-1
    const id=p.loader.open({url:p.stream.local,respondHeader(){if(when==='head')active=false},
      respondData(_,offset,chunk){delivered+=chunk.byteLength; active=false;return chunk.byteLength},
      finishLoading(_,status){exit=status}})
    p.loader.read(id,0,150000)
    await flush()
    assert.equal(delivered,when==='head'?0:65536)
    assert.equal(exit,4)
    assert.equal(f.requests.length,1)
    assert.equal(f.closed(),2)
  }
})

test('native callbacks ignore superseded streams, update late durations, and merge repeated cloud seeks', async () => {
  const {p,actions} = playerFixture(fixture())
  try {
    await p.load(p.url,p.title)
    const first=p.player
    first.duration=0
    await p.onState(first,'prepared',p.generation)
    first.events.durationUpdate(60000)
    assert.equal(p.duration,60000)
    first.events.timeUpdate(12000)
    first.events.bufferingUpdate(4,8500)
    assert.equal(p.bufferedUntil,20500)
    first.events.bufferingUpdate(3,50)
    assert.equal(p.bufferedUntil,20500)
    p.seek(3000)
    p.seek(34000)
    p.seek(50000)
    first.events.timeUpdate(3100)
    assert.equal(p.playhead,50000)
    first.events.seekDone(3000)
    assert.equal(p.playhead,50000)
    first.events.seekDone(50000)
    assert.equal(p.seeking,-1)
    assert.deepEqual(actions,['play',3000,50000])
    await p.load(p.url,p.title)
    first.events.durationUpdate(40000)
    first.events.timeUpdate(11500)
    first.events.seekDone(3000)
    first.events.error({code:30})
    first.events.subtitleUpdate({text:'old'})
    first.events.videoSizeChange(1080,1920)
    assert.deepEqual([p.duration,p.playhead,p.videoWidth,p.caption,p.error],[0,0,0,'',''])
    const second=p.player
    await p.release()
    second.events.durationUpdate(30)
    second.events.error({code:90})
    second.events.videoSizeChange(1080,1920)
    assert.deepEqual([p.duration,p.videoWidth,p.error],[0,0,''])
  } finally { p.aboutToDisappear() }
})

test('late resume confirmation and native position updates unlock cloud progress without erasing it at zero', async t => {
  t.mock.timers.enable({apis:['setTimeout','Date'],now:40000})
  for (const reason of ['timeout','background','timeOnly','newer']) {
    const {p} = playerFixture(fixture())
    const writes = []
    try {
      await p.load(p.url,p.title)
      const first = p.player
      p.activeMark = { read: () => 22000, write: value => writes.push(value) }
      await p.onState(first,'prepared',p.generation)
      assert.equal(p.seeking,22000)
      if (reason === 'background') {
        p.foreground = false
        p.pauseHidden()
        p.foreground = true
      } else t.mock.timers.tick(1550)
      assert.equal(p.seeking,-1)
      first.events.timeUpdate(0)
      p.persist(0)
      assert.deepEqual(writes,[])
      if (reason === 'newer') {
        p.seek(47000)
        first.events.seekDone(22000)
        assert.equal(p.seeking,47000)
        assert.equal(p.playhead,47000)
        assert.deepEqual(writes,[])
        first.events.seekDone(47000)
      } else if (reason !== 'timeOnly') {
        first.events.seekDone(22000)
        assert.equal(p.restoringMark,0,reason)
      }
      t.mock.timers.tick(11000)
      first.events.timeUpdate(58000)
      assert.equal(writes.at(-1),58000,reason)
      first.events.seekDone(22000)
      assert.equal(p.playhead,58000)
    } finally { await p.release() }
  }
})

test('a failed local image detaches its view so retry can mount the same URI', async () => {
  const f = fixture(() => assert.fail('a local image must not use the network'))
  const Doc = documentClass(f.OnlineReader, f.previewError, {}, {}, {}, {},
    { PdfController: class {} }, {}, () => true)
  const doc = new Doc()
  const path = 'file://docs/retry.png'
  Object.assign(doc, { title: 'retry.png', url: path })
  doc.aboutToAppear()
  await doc.load()
  assert.equal(doc.imagePath, path)
  doc.imageWidth = 320
  doc.zoomTo(3, 40, 0)
  doc.imageFailed()
  assert.equal(doc.imagePath, '')
  assert.equal(doc.status, '图片读取失败')
  await doc.load(true)
  assert.equal(doc.imagePath, path)
  assert.equal(doc.imageZoom, 1)
  assert.equal(doc.shiftX, 0)
  assert.equal(doc.status, '')
  doc.aboutToDisappear()
  doc.imageFailed()
  assert.equal(doc.status, '')
})
