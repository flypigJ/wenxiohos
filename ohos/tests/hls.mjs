import { test } from 'node:test'
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import * as sys from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { randomUUID } from 'node:crypto'
import { hlsHost, playlist, publicIP, relative } from '../entry/src/main/ets/transfers/Playlist.ts'

const origin = 'https://video.example.org'
const master = origin + '/folder/show.m3u8?token=not-a-real-secret'
const vod = '#EXTM3U\n#EXTINF:5,\n1.ts\n#EXTINF:5,\n2.ts\n#EXT-X-ENDLIST'

test('HLS relative URLs do not inherit queries or cross origins', () => {
  assert.equal(relative(master, '1.ts'), origin + '/folder/1.ts')
  assert.equal(relative(master, '../files/2.ts?q=x'), origin + '/files/2.ts?q=x')
  for (const bad of ['http://localhost', 'https://192.168.1.50', 'https://domain.local', 'https://user:x@abc.org', 'file:///bin']) {
    assert.throws(() => hlsHost(bad))
  }
  for (const external of ['//other.example.org/v', 'https://other.example.org/v', 'file:///etc/hosts']) {
    assert.throws(() => relative(master, external))
  }
  for (const ip of ['::1','fe80::123','127.0.0.1','10.1.2.3','169.254.169.254','172.17.0.1','::ffff:127.0.0.1','100.64.1.2']) {
    assert.equal(publicIP(ip), false)
  }
  assert.ok(publicIP('1.1.1.1'))
  assert.ok(publicIP('2606:4700:4700::1111'))
})

test('Master picks highest muxed stream and media plans honor explicit and implicit offsets', () => {
  const root = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=40\nlow/x.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=90\nhigh/x.m3u8'
  assert.equal(playlist(master, root).variant, origin + '/folder/high/x.m3u8')
  const fmp4 = '#EXTM3U\n#EXT-X-MAP:URI="all.mp4",BYTERANGE="100@0"\n#EXTINF:1,\n#EXT-X-BYTERANGE:128@100\nall.mp4\n#EXTINF:2,\n#EXT-X-BYTERANGE:120\nall.mp4\n#EXT-X-ENDLIST'
  const plan = playlist(master, fmp4)
  assert.equal(plan.extension, '.mp4')
  assert.deepEqual(plan.pieces.map(p => p.offset), [0, 100, 228])
  assert.equal(playlist(master, vod).extension, '.ts')
})

test('Live, encrypted and missing segments yield explicit failures', () => {
  assert.throws(() => playlist(master, vod.replace('#EXT-X-ENDLIST', '')), /直播/)
  assert.throws(() => playlist(master, vod.replace('1.ts', '#EXT-X-KEY:METHOD=AES-128,URI="key"\n1.ts')), /加密/)
  assert.throws(() => playlist(master, vod.replace('1.ts', '#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES\n1.ts')), /DRM/)
  assert.throws(() => playlist(master, vod.replace('2.ts', '#EXT-X-GAP\n2.ts')), /缺失/)
  assert.throws(() => playlist(master, vod.replace('2.ts', 'https://unrelated.example.org/2.ts')), /域名/)
})

const code = ['TransferModel.ts','Playlist.ts','Hls.ets','Queue.ets'].map(name =>
  sys.readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const accounts = {onRevoked() {}}
const Encoder = class { encodeInto(value) { return new TextEncoder().encode(value) } }
const writeSync = (fd, bytes) => sys.writeSync(fd, new Uint8Array(bytes))
const create = new Function('AccountStore','connection','rcp','fs','util','clearTimeout','setTimeout',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn { Queue, Phase }')
test('VOD queue writes chunks sequentially and retries a failed segment without duplicating bytes', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(), 'wenxi-hls-'))
  t.after(() => sys.rmSync(filesDir, {recursive: true,force: true}))
  const fs = {
    ...sys, writeSync, accessSync: sys.existsSync, readTextSync: p => sys.readFileSync(p, 'utf8'),
    OpenMode: { CREATE: sys.constants.O_CREAT, READ_WRITE: sys.constants.O_RDWR,
      WRITE_ONLY: sys.constants.O_WRONLY, TRUNC: sys.constants.O_TRUNC },
    openSync: (p, mode) => ({ fd: sys.openSync(p, mode) }),
    open: (p, mode) => fs.openSync(p, mode),
    write: (fd, bytes, options) => sys.writeSync(fd, new Uint8Array(bytes), 0, bytes.byteLength, options.offset),
    fsync: sys.fsyncSync, truncate: sys.ftruncateSync, stat: sys.fstatSync, close: sys.closeSync,
    unlink: sys.unlinkSync
  }
  const calls = []
  class Request { constructor(url) {this.url = url} }
  const data = id => {
    const buf = new Uint8Array(188).fill(id)
    buf[0] = 0x47
    return buf
  }
  let fail = true
  const rcp = { Request, createSession: () => ({close(){}, cancel(){}, async fetch(req) {
    assert.equal(req.configuration.transfer.autoRedirect, false)
    assert.deepEqual(req.configuration.dns.dnsRules[0].ipAddresses, ['1.1.1.1'])
    calls.push(req.url)
    if (req.url === master) await req.destination(new TextEncoder().encode(vod).buffer)
    else {
      const id = Number(req.url.endsWith('1.ts') ? 1 : 2)
      const buffer = data(id).buffer
      await req.destination(buffer.slice(0, 50))
      if (id === 2 && fail) throw new Error('mock connection closed')
      await req.destination(buffer.slice(50))
    }
    return {statusCode: 200}
  } }) }
  const connection = { getAddressesByName: async () => [{address:'1.1.1.1'}] }
  const util = { TextEncoder: Encoder, generateRandomUUID: () => randomUUID(), TextDecoder: {create: () => ({ decodeToString: b => new TextDecoder().decode(b)})} }
  const {Queue, Phase} = create(accounts, connection, rcp, fs, util, () => {}, () => -1)
  await Queue.init({ filesDir })
  await Queue.add(master, 'v.m3u8')
  const item = Queue.all()[0]
  await Queue.tick()
  await Queue.hls.get(item.tid).work
  assert.equal(item.phase, Phase.Failed)
  assert.equal(item.received, 188)
  fail = false
  Queue.resume(item)
  await Queue.tick()
  await Queue.hls.get(item.tid).work
  assert.equal(item.phase, Phase.Done)
  assert.equal(item.name, 'v.ts')
  assert.deepEqual(sys.readFileSync(Queue.path(item)), Buffer.concat([data(1), data(2)]))
  assert.deepEqual(calls, [master, origin+'/folder/1.ts', origin+'/folder/2.ts', origin+'/folder/2.ts'])
  assert.doesNotMatch(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8'), /token=|example.org/)
  await Queue.remove(item)
  assert.equal(Queue.all().length, 0)
})

test('Pause and cancellation interrupt a running playlist request, remove state and never send a header', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(), 'wenxi-cancel-'))
  t.after(() => sys.rmSync(filesDir, {recursive: true, force: true}))
  const fs = {
    ...sys, writeSync, accessSync: sys.existsSync,
    OpenMode: {CREATE: sys.constants.O_CREAT, WRITE_ONLY: sys.constants.O_WRONLY, TRUNC: sys.constants.O_TRUNC},
    openSync: (p, flags) => ({fd: sys.openSync(p, flags)})
  }
  let ready = Promise.withResolvers()
  let cancelCount = 0
  let headerCount = 0
  let next = Promise.withResolvers()
  class Request { constructor(url) { this.url = url } }
  const connection = { getAddressesByName: async () => [{address:'1.1.1.1'}] }
  const rcp = { Request, createSession: () => ({
    close() {},
    cancel() { cancelCount++; next.reject(new Error('cancelled')) },
    async fetch(req) {
      if (req.headers) headerCount++
      ready.resolve()
      return next.promise
    }
  }) }
  const { Queue, Phase } = create(accounts, connection, rcp, fs, {TextEncoder: Encoder, generateRandomUUID: () => randomUUID()}, () => {}, () => -1)
  await Queue.init({ filesDir })
  await Queue.add(master, 'clip.m3u8')
  const item = Queue.all()[0]
  await Queue.tick()
  await ready.promise
  await Queue.pause(item)
  assert.equal(item.phase, Phase.Paused)
  ready = Promise.withResolvers()
  next = Promise.withResolvers()
  Queue.resume(item)
  await Queue.tick()
  await ready.promise
  await Queue.remove(item)
  assert.equal(cancelCount, 2)
  assert.equal(headerCount, 0)
  assert.equal(Queue.all().length, 0)
  assert.equal(Queue.hls.size, 0)
})
