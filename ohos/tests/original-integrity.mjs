// In-memory queue, service and file descriptors. No local payloads, accounts
// or network transfers are created.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code = ['transfers/TransferModel.ts', 'transfers/DownloadSource.ets', 'transfers/OriginalFileCheck.ets',
  'transfers/Queue.ets', 'cloud/OriginalRecovery.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('AccountStore', 'hash', 'util', 'fs', 'batteryInfo', 'request', 'WifiAccess',
  'TemporaryCopies', 'originalStamp', 'validOriginalStamp', 'reopenOriginal', 'DownloadDestination', 'setTimeout',
  stripTypeScriptTypes(code, { mode: 'transform' }) +
    '\nreturn { Queue, Download, Phase, OriginalRecovery, OriginalFileCheck, Delivery }')
const turn = () => new Promise(resolve => setImmediate(resolve))
const root = '/sandbox/transfers', journal = root + '/queue.json', owner = 'one'
const digest = value => createHash('md5').update(value).digest('hex')
const signature = 'o1r' + ('.' + 'a'.repeat(64)).repeat(3)
const block = 256 * 1024

async function setup(size = block * 2 + 21) {
  const bytes = Buffer.alloc(size, 7)
  const s = { bytes, starts: [], reads: [], deletes: [], exports: [], closed: 0, renewed: 0,
    charge: 100, paced: 0, active: owner, online: true, descriptors: new Map(), serial: 1 }
  const files = new Map([[root, '']]), tasks = new Map()
  const State = { INITIALIZED: 0, RUNNING: 1, PAUSED: 2, COMPLETED: 3, FAILED: 4, WAITING: 5, RETRYING: 6 }
  const agent = {
    Action: { DOWNLOAD: 1 }, Network: { WIFI: 1, ANY: 2 }, Mode: { BACKGROUND: 1 }, State,
    async create(_, config) {
      const tid = 'job-' + s.serial++
      const task = { tid, config, state: State.INITIALIZED, on() {}, off() {},
        async start() { this.state = State.RUNNING; s.starts.push(tid) },
        async pause() { this.state = State.PAUSED }, async resume() { await this.start() } }
      tasks.set(tid, task)
      return task
    },
    async getTask(_, tid) {
      if (!tasks.has(tid)) throw Object.assign(Error('gone'), { code: 21900006 })
      return tasks.get(tid)
    },
    async show(tid) {
      const task = await this.getTask(null, tid)
      return { tid, action: 1, saveas: task.config.saveas, progress: { state: task.state, sizes: [size],
        processed: task.state === State.COMPLETED ? size : 0 } }
    },
    async remove(tid) { s.duringRemoval?.(); tasks.delete(tid) }
  }
  const fs = {
    OpenMode: {}, accessSync: name => files.has(name), openSync: fd => ({ fd }), fsyncSync() {}, closeSync() {},
    writeSync(fd, data) { files.set(fd, Buffer.from(data).toString()); return data.byteLength },
    readTextSync: name => files.get(name), renameSync(from, to) { files.set(to, files.get(from)); files.delete(from) },
    statSync: name => files.get(name).stat, stat: async fd => s.descriptors.get(fd).stat,
    async open(path) {
      const fd = randomUUID()
      s.descriptors.set(fd, files.get(path))
      assert.equal(s.descriptors.size, 1, 'verification reads are serialized')
      return { fd }
    },
    async read(fd, data, { offset, length }) {
      assert.ok(length <= block && length > 0)
      s.reads.push(offset)
      await s.duringRead?.(offset)
      const count = Math.min(s.short || length, length)
      s.descriptors.get(fd).bytes.copy(Buffer.from(data), 0, offset, offset + count)
      return count
    },
    async close(fd) { assert.equal(s.descriptors.delete(fd), true); s.closed++ },
    unlinkSync(name) { s.deletes.push(name); files.delete(name) },
    async unlink(name) { s.beforeUnlink?.(); this.unlinkSync(name) }
  }
  const store = { onRevoked() {}, ownerId: () => s.active, downloadId: () => s.active, expired: () => !s.online,
    ownerAvailable: (_, id) => s.online && id === s.active, watching: () => () => s.online && s.active === owner }
  const hash = { createHash(name) {
    const h = createHash(name)
    return { update: data => h.update(Buffer.from(data)), digest: () => h.digest('hex') }
  } }
  const util = { generateRandomUUID: () => randomUUID(), TextEncoder: class { encodeInto(v) { return new TextEncoder().encode(v) } } }
  const destination = { check() {}, restore: rows => rows, async save(_, folder, row, current) {
    assert.ok(row.verifiedFile && !row.integrity && current())
    s.exports.push(row.tid)
  } }
  const delay = (callback, ms) => {
    if (ms === 12) { s.paced++; return setImmediate(callback) }
    return setTimeout(callback, ms)
  }
  s.restart = async () => {
    const api = build(store, hash, util, fs, { get batterySOC() { return s.charge } }, { agent },
      { unmetered: () => true }, { originalReceipt: () => 'b'.repeat(64) }, () => signature, key => key === signature,
      () => async (current, register, fast) => {
        s.renewed++
        assert.ok(current() && !fast)
        return { url: 'https://example.invalid/renew', headers: {}, bytes: size }
      }, destination, delay)
    Object.assign(s, api)
    api.Queue.schedule = () => {}
    await api.Queue.init({ filesDir: '/sandbox' }, new api.OriginalRecovery())
    api.Queue.options().concurrency = 1
    api.Queue.options().downloadFolder = 'group'
    api.Queue.index.folders = [{ id: 'group' }]
  }
  s.snapshot = () => files.get(journal)
  s.add = async (temporary = '', platform = 'uc') => {
    const name = 'item-' + s.serial + '.bin'
    await s.Queue.add('https://example.invalid/private', name, {}, undefined, size, platform, owner, () => true,
      async () => {}, false, temporary, '', { file: { id: 'example', name, bytes: size, md5: digest(bytes) }, path: [] })
    return s.Queue.all()[0]
  }
  s.put = (row, wrong = false, part = false) => {
    const path = s.Queue.path(row) + (part ? '.part' : '')
    const data = Buffer.from(bytes)
    if (wrong) data[0] ^= 1
    files.set(path, { bytes: data,
      stat: { size, ino: s.serial++, mtimeNs: 123n, ctimeNs: 345n, isFile: () => true } })
    return path
  }
  s.finish = async (row, wrong = false) => {
    s.put(row, wrong)
    tasks.get(row.tid).state = State.COMPLETED
    await s.Queue.tick(true)
    await turn()
  }
  s.idle = async () => {
    for (let n = 0; n < 40; n++) {
      await turn()
      if (!s.Queue.checking && !s.Queue.copying && !s.Queue.preparing.size) return
    }
    assert.fail('work did not settle')
  }
  await s.restart()
  return s
}

test('only full original MD5 fields are accepted; proof stays scoped to the original', async () => {
  const s = await setup()
  const hint = { file: { bytes: s.bytes.length, md5: digest(s.bytes).toUpperCase() }, path: [] }
  const recovery = new s.OriginalRecovery()
  for (const platform of ['uc', 'aliyun', 'guangya', 'xunlei', 'tianyi', 'pan123', 'quark', 'baidu', 'pikpak']) {
    const item = Object.assign(new s.Download(), { tid: 'task', file: 'id_f', owner, platform, expectedSize: hint.file.bytes })
    item.original = recovery.capture(item, hint)
    const trusted = ['uc', 'aliyun', 'guangya', 'xunlei', 'tianyi'].includes(platform)
    assert.equal(!!item.integrity, trusted, platform)
    if (!trusted) continue
    assert.ok(recovery.matchesContent(item, digest(s.bytes)))
    item.integrity.expected = '1'.repeat(64)
    assert.equal(recovery.valid(item), false)
    item.integrity = undefined
    assert.equal(recovery.valid(item), false)
  }
})

test('foreground-only verification reuses a checked prefix, gates export and never hashes a completed file twice', async () => {
  const s = await setup()
  const row = await s.add()
  await s.finish(row)
  assert.equal(row.phase, s.Phase.Waiting)
  assert.equal(s.reads.length + s.exports.length, 0)
  assert.ok(!s.snapshot().includes(digest(s.bytes)) && !s.snapshot().includes('example.invalid'))
  s.duringRead = offset => { if (offset === block) s.Queue.setForeground(false) }
  s.Queue.setForeground(true)
  await s.idle()
  assert.deepEqual(s.reads, [0, block])
  assert.equal(s.closed, 1)
  assert.equal(s.exports.length, 0)
  s.duringRead = undefined
  s.Queue.setForeground(true)
  await s.idle()
  assert.equal(row.phase, s.Phase.Done)
  assert.deepEqual(s.exports, [row.tid])
  assert.deepEqual(s.reads, [0, block, block, 2 * block])
  assert.equal(s.Queue.verify(row), true)
  await s.restart()
  s.Queue.setForeground(true)
  await s.idle()
  assert.equal(s.Queue.verify(s.Queue.all()[0]), true)
  assert.equal(s.reads.length, 4)
  assert.deepEqual(s.exports, [row.tid])
})

test('changed files are never resumed, published or deleted on restart, after reading or on explicit removal', async () => {
  for (const stage of ['pending', 'reading', 'verified']) {
    const s = await setup()
    let row = await s.add()
    await s.finish(row)
    if (stage === 'pending') {
      s.put(row)
      await s.restart()
      row = s.Queue.all()[0]
    }
    if (stage === 'reading') s.duringRead = offset => { if (!offset) s.put(row) }
    s.Queue.setForeground(true)
    await s.idle()
    if (stage === 'verified') {
      assert.equal(row.phase, s.Phase.Done)
      s.put(row)
      await s.restart()
      row = s.Queue.all()[0]
    } else assert.deepEqual(s.exports, [], stage)
    assert.equal(row.phase, s.Phase.Invalid)
    if (stage === 'pending') assert.equal(s.reads.length, 0)
    await s.Queue.remove(row)
    assert.deepEqual(s.deletes, [])
  }
})

test('mismatch waits for explicit retry and obtains a fresh original without reusing the failed bytes', async () => {
  for (const temporary of ['', randomUUID()]) {
    const s = await setup()
    let row = await s.add(temporary)
    const old = s.Queue.path(row)
    s.Queue.setForeground(true)
    await s.finish(row, true)
    await s.idle()
    assert.equal(row.phase, s.Phase.Failed)
    assert.equal(row.integrity.mismatch, true)
    assert.equal(s.deletes.length + s.exports.length + s.renewed, 0)
    await s.restart()
    s.Queue.setForeground(true)
    row = s.Queue.all()[0]
    assert.equal(row.phase, s.Phase.Failed)
    assert.equal(s.renewed, 0)
    await s.Queue.resume(row)
    await s.idle()
    assert.deepEqual(s.deletes, [old])
    assert.equal(s.renewed, 1)
    assert.equal(row.received, 0)
    assert.notEqual(s.Queue.path(row), old)
    assert.equal(row.temporary, temporary)
    await s.Queue.tick()
    await s.finish(row)
    await s.idle()
    assert.equal(row.phase, s.Phase.Done)
    assert.deepEqual(s.exports, [row.tid])
  }
})

test('global connection choices respect provider caps when staging personal originals', async () => {
  const s = await setup()
  const queue = s.Queue
  queue.setConnections('', 128)
  assert.equal(queue.configuredLanes('tianyi'), 64)
  assert.equal(queue.configuredLanes('uc'), 128)
  queue.setConnections('xunlei', 4)
  assert.equal(queue.configuredLanes('xunlei'), 4)
  const file = {name:'item.bin', bytes:s.bytes.length, md5:digest(s.bytes)}
  const group = {id:'batch', title:'items', path:file.name, safePath:[file.name]}
  assert.equal(await queue.planOriginal('aliyun', owner, {file, path:[]}, group, () => true), true)
  assert.equal(queue.finishBatch(group.id,{added:1, failed:0, stopped:false, emptyPaths:[]}), true)
  const row = queue.all()[0]
  assert.equal(row.plannedLanes, 8)
  assert.equal(row.integrity.lanes, 8)
  assert.equal(s.renewed, 0)
})

test('retrying a mismatch preserves old signed global limits and accepts new provider-capped limits after restart', async () => {
  for (const legacy of [false, true]) {
    const s = await setup()
    s.Queue.setConnections('', 64)
    // Older queues captured the global preference before applying the drive limit.
    if (legacy) s.Queue.configuredLanes = () => 64
    let row = await s.add('', 'aliyun')
    assert.equal(row.integrity.lanes, legacy ? 64 : 8)
    s.Queue.setForeground(true)
    await s.finish(row, true)
    await s.idle()
    await s.restart()
    row = s.Queue.all()[0]
    assert.equal(row.integrity.mismatch, true)
    // Simulate a restart between committing the replacement and admitting it.
    s.Queue.tick = async () => {}
    await s.Queue.resume(row)
    assert.equal(s.deletes.length, 1)
    assert.equal(s.renewed, 0)
    assert.equal(s.Queue.validPlan(row), true)
    await s.restart()
    row = s.Queue.all()[0]
    assert.equal(row.phase, s.Phase.Paused)
    assert.equal(s.renewed, 0)
    await s.Queue.resume(row)
    await s.idle()
    assert.equal(s.renewed, 1)
    await s.Queue.tick()
    s.Queue.setForeground(true)
    await s.finish(row)
    await s.idle()
    assert.equal(row.phase, s.Phase.Done)
  }
})

test('an unsupported lane setting cannot retire or unlink a mismatched file on retry', async () => {
  const s = await setup()
  s.Queue.configuredLanes = () => 17
  const row = await s.add('', 'aliyun')
  s.Queue.setForeground(true)
  await s.finish(row, true)
  await s.idle()
  const tid = row.tid
  let retired = 0
  s.duringRemoval = () => { retired++ }
  await assert.rejects(s.Queue.resume(row), /核对原下载任务/)
  assert.equal(row.tid, tid)
  assert.equal(row.integrity.mismatch, true)
  assert.equal(s.deletes.length + retired + s.renewed, 0)
})

test('an unreadable sandbox original retries only local checks, with bounded short reads and low-power pacing', async () => {
  const s = await setup(4 * block + 11)
  s.charge = 12
  const row = await s.add()
  s.duringRead = () => { throw Error('storage') }
  s.Queue.setForeground(true)
  await s.finish(row)
  await s.idle()
  assert.equal(row.phase, s.Phase.Failed)
  assert.equal(s.exports.length, 0)
  s.duringRead = undefined
  s.short = 65535
  await s.Queue.resume(row)
  await s.idle()
  assert.equal(row.phase, s.Phase.Done)
  assert.ok(s.paced > 0)
  assert.equal(s.renewed + s.deletes.length, 0)
  assert.equal(s.starts.length, 1)
})

test('a blocked local read releases network admission; removing it cannot publish a stale result', async () => {
  const s = await setup()
  const first = await s.add(), second = await s.add()
  let release
  s.duringRead = () => new Promise(resolve => { release = resolve })
  s.Queue.setForeground(true)
  await s.finish(first)
  assert.deepEqual(s.starts, [first.tid, second.tid])
  await s.finish(second)
  assert.equal(s.descriptors.size, 1)
  await s.Queue.remove(first)
  s.duringRead = undefined
  release()
  await s.idle()
  assert.equal(s.descriptors.size, 0)
  assert.deepEqual(s.exports, [second.tid])
})

test('failed removal while verifying pauses the file through restart until explicit local verification', async () => {
  for (const point of ['duringRemoval', 'beforeUnlink']) {
    const s = await setup()
    let row = await s.add(randomUUID())
    const lease = row.temporary
    let release
    s.duringRead = () => new Promise(resolve => { release = resolve })
    s.Queue.setForeground(true)
    await s.finish(row)
    assert.equal(s.descriptors.size, 1)
    s[point] = () => { throw Error('busy') }
    await assert.rejects(s.Queue.remove(row), /未能停止|busy/)
    s[point] = s.duringRead = undefined
    release()
    await s.idle()
    assert.equal(row.phase, s.Phase.Paused)
    assert.match(row.detail, /移除/)
    assert.equal(s.descriptors.size + s.exports.length + s.deletes.length, 0)
    assert.equal(s.Queue.checks.size, 0)
    await s.restart()
    row = s.Queue.all()[0]
    s.Queue.setForeground(true)
    await s.idle()
    assert.equal(row.phase, s.Phase.Paused)
    assert.equal(row.temporary, lease)
    assert.equal(s.exports.length, 0)
    await s.Queue.resume(row)
    await s.idle()
    assert.equal(row.phase, s.Phase.Done)
    assert.deepEqual(s.exports, [row.tid])
    assert.equal(s.starts.length, 1)
    assert.equal(s.renewed + s.deletes.length, 0)
  }
})

test('a split-file publication requires the same proof and waits for foreground after restart', async () => {
  const s = await setup()
  const row = await s.add()
  row.rangeLanes = 4
  row.transport = 'stream'
  s.put(row, false, true)
  await s.Queue.publish(row)
  assert.equal(row.phase, s.Phase.Waiting)
  assert.equal(row.publishing, false)
  assert.equal(s.exports.length + s.reads.length, 0)
  await s.restart()
  s.Queue.setForeground(true)
  await s.idle()
  assert.equal(s.Queue.all()[0].phase, s.Phase.Done)
  assert.deepEqual(s.exports, [row.tid])
})
