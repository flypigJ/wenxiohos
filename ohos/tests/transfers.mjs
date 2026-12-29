// Node 24. The download engine runs against simulated platform services. No external network.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import * as sys from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { randomUUID } from 'node:crypto'

const source = ['TransferModel.ts', 'Parallel.ets', 'Queue.ets'].map(name =>
  sys.readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('request', 'http', 'fs', 'util', 'setTimeout', 'clearTimeout',
  stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { checkedUrl, safeName, sliceAt, validResponse, rangeTotal, Queue, Phase, Download, sample, Parallel }')
const fs = {
  ...sys,
  accessSync: sys.existsSync,
  readTextSync: p => sys.readFileSync(p, 'utf8'),
  OpenMode: { CREATE: sys.constants.O_CREAT, READ_WRITE: sys.constants.O_RDWR,
    WRITE_ONLY: sys.constants.O_WRONLY, TRUNC: sys.constants.O_TRUNC },
  openSync: (p, mode) => ({ fd: sys.openSync(p, mode) }),
  open: (p, mode) => fs.openSync(p, mode),
  write: (fd, bytes, options) => sys.writeSync(fd, new Uint8Array(bytes), 0, bytes.byteLength, options.offset),
  fsync: sys.fsyncSync,
  stat: sys.fstatSync,
  close: sys.closeSync,
  unlink: sys.unlinkSync
}
function load(agent, http) {
  return factory({ agent }, http, fs, { generateRandomUUID: () => randomUUID() }, () => 1, () => {})
}
const pure = load()

test('URLs, filename traversal, Unicode, extensions and signed links', () => {
  assert.equal(pure.checkedUrl(' https://a/x?t=2#f '), 'https://a/x?t=2')
  for (const invalid of ['file:///etc/passwd', 'https://user:p@site/x', 'https://a/\r\nb', 'https:///x']) {
    assert.throws(() => pure.checkedUrl(invalid))
  }
  assert.equal(pure.safeName('', 'https://a/%E6%8A%A5%E5%91%8A.pdf?t=secret'), '报告.pdf')
  assert.equal(pure.safeName('', 'https://a'), 'download.bin')
  assert.ok(!pure.safeName('../../a.mp4', '').includes('/'))
  assert.ok(pure.safeName('龙'.repeat(128) + '.mp4', '').endsWith('.mp4'))
})

test('Range requires a strong ETag, exact offsets and size', () => {
  assert.equal(pure.rangeTotal('bytes 0-0/9000', '"v1"'), 9000)
  assert.equal(pure.rangeTotal('bytes 0-0/9000', 'W/"v1"'), 0)
  const part = pure.sliceAt(4, 9000, 2048)
  assert.ok(pure.validResponse('bytes 8192-8999/9000', 808, part, 9000))
  assert.ok(!pure.validResponse('bytes 0-807/9000', 808, part, 9000))
  assert.ok(!pure.validResponse('bytes 8192-8999/9000', 807, part, 9000))
})

test('System queue persists no URL or headers and enforces concurrency, rate cap, pause, resume, cleanup', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(), 'wenxi-queue-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const state = { INITIALIZED: 0, RUNNING: 1, PAUSED: 2, COMPLETED: 3 }
  const tasks = new Map()
  const agent = {
    Action: { DOWNLOAD: 0 }, Network: { ANY: 0, WIFI: 1 }, Mode: { BACKGROUND: 0 }, State: state,
    create: async (ctx, cfg) => {
      const task = {
        tid: String(tasks.size), cfg, status: 0, limit: 0,
        setMaxSpeed: async n => { task.limit = n },
        start: async () => { task.status = 1 }, pause: async () => { task.status = 2 },
        resume: async () => { task.status = 1 }
      }
      tasks.set(task.tid, task)
      return task
    },
    getTask: async (ctx, tid) => tasks.get(tid),
    show: async tid => ({ progress: { state: tasks.get(tid).status, processed: 0, sizes: [0] } }),
    remove: async tid => tasks.delete(tid)
  }
  const { Queue } = load(agent)
  await Queue.init({ filesDir })
  Queue.configure(1, true, 256, true)
  await Queue.add('https://a/d.m3u8?t=secret', 'test.m3u8', { Authorization: 'Basic secret' })
  assert.equal(Queue.hls.size, 0)
  await Queue.add('https://a/next', 'test.m3u8', { Authorization: 'Basic secret' })
  await Queue.tick()
  const first = tasks.get('0'), second = tasks.get('1')
  assert.equal(first.cfg.redirect, false)
  assert.equal(first.cfg.network, 1)
  assert.equal(first.limit, 256 * 1024)
  assert.equal(first.status, 1)
  assert.equal(second.status, 0)
  assert.notEqual(first.cfg.saveas, second.cfg.saveas)
  const index = join(filesDir, 'transfers/queue.json')
  assert.doesNotMatch(sys.readFileSync(index, 'utf8'), /https:|secret|Authorization/)
  await Queue.pause(Queue.all()[1])
  assert.equal(first.status, 2)
  const restored = load(agent).Queue
  await restored.init({ filesDir })
  assert.equal(second.status, 1)
  restored.resume(restored.all()[1])
  await restored.remove(restored.all()[0])
  await restored.tick()
  assert.equal(first.status, 1)
  sys.writeFileSync(index, '{bad')
  const recovered = load(agent).Queue
  await recovered.init({ filesDir })
  assert.match(recovered.warning, /损坏/)
  assert.equal(recovered.all().length, 0)
})

test('Out-of-order parallel writes reconstruct all bytes and reject an ETag change', async t => {
  const dir = sys.mkdtempSync(join(tmpdir(), 'wenxi-range-'))
  t.after(() => sys.rmSync(dir, { recursive: true, force: true }))
  const input = Buffer.alloc(9 * 1024 * 1024 + 7)
  for (let i = 0; i < input.length; i++) input[i] = i % 199
  let changed = false
  const http = {
    RequestMethod: { GET: 0 }, HttpDataType: { ARRAY_BUFFER: 0 },
    createHttp: () => ({ destroy() {}, async request(url, options) {
      const [first, last] = options.header.Range.slice(6).split('-').map(Number)
      if (first === 0 && last > 0) await new Promise(r => setTimeout(r, 10))
      return { responseCode: 206, result: input.buffer.slice(first, last + 1),
        header: { ETag: changed && first > 0 ? '"b"' : '"a"',
          'Content-Range': 'bytes ' + first + '-' + last + '/' + input.length } }
    } })
  }
  const { Parallel, Download } = load(null, http)
  const path = join(dir, 'partial')
  assert.equal(await new Parallel('https://example.org/file', new Download()).start(path), true)
  assert.ok(sys.readFileSync(path).equals(input))
  changed = true
  assert.equal(await new Parallel('https://example.org/file', new Download()).start(path), false)
})
