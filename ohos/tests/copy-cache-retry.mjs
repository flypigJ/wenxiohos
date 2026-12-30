// Read only the module under test. Its own source bytes exercise the real
// checksums without generating a file, directory, login or network request.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { loadDrive } from './support/drive.mjs'

const code = readFileSync(new URL('../entry/src/main/ets/cloud/copy/DriveCopy.ets', import.meta.url))
const md5 = createHash('md5').update(code).digest('hex')
const noop = () => {}
const modules = ['Capabilities.ts', 'copy/CopyPolicy.ets', 'copy/CopySource.ets', 'copy/CopyCache.ets',
  'copy/DriveCopy.ets', 'uploads/UploadFile.ets', 'uploads/UploadSession.ets', 'uploads/UploadTask.ets',
  'uploads/UploadQueue.ets']

function state() {
  const owner = Symbol(), destination = Symbol()
  const s = {valid: true, verified: true, reads: [], sends: 0, rapid: 0, tickets: 0, checks: 0,
    source: owner, target: destination, failure: 'network', now: 10, checksums: 0, writes: 0, pins: 0}
  const current = () => s.valid
  const target = { platform: 'pan123', ownerId: destination, valid: current }
  const row = {id: md5, name: 'DriveCopy.ets', bytes: code.length, md5, folder: false, modified: 1}
  const stat = {size: code.length, location: 1, ino: 1n, mtime: 1, ctimeNs: 1n, mtimeNs: 1n,
    isFile: () => true, isSymbolicLink: () => false}
  const handles = new Set()
  const open = () => {
    const fd = Symbol()
    handles.add(fd)
    return {fd}
  }
  const timers = new Map()
  const {DriveCopy, CopyCache, UploadTask, UploadQueue, UploadSession} = loadDrive(modules,
    ['DriveCopy','CopyCache','UploadTask','UploadQueue','UploadSession'], {
      Queue: {options:()=>({limit:0,retryLimit:0}),configuredLanes:()=>0}, RangePool: {cooling:()=>false},
    Date: {now: () => s.now}, setInterval: noop, clearInterval: noop,
      setTimeout(fn, ms) { timers.set(fn, ms); return fn }, clearTimeout(fn) { timers.delete(fn) },
      mimeOf: () => '', extension: () => '', UploadRow: null, uploadError: x => x, UploadSelection: class {},
      AccountStore: {watching: () => current, ownerId: () => owner, canRelogin: () => s.verified,
        active: () => ({subject: owner}), verifyCopy: (key, id) => key === target && id === destination},
      WifiAccess: {acquire: async () => !!++s.pins, release: async () => --s.pins, valid: () => s.pins > 0},
      DriveLogin: {expired: () => false, open: async () => ({
        connect: async () => {}, close: () => s.onClose?.(), list: async () => [row], identify: async () => s.source,
        direct: async () => { s.tickets++; return {url: 'https://cdn.example.test/', headers: {}} }
      })},
      OnlineReader: class {
        close() {}
        async read(length) {
          s.reads.push(length)
          if (s.denied) throw new Error('denied')
          const offset = code.byteOffset + (s.wrongPrefix ? 1 : 0)
          return {total: code.length, type: 'application/octet-stream', version: '',
            data: code.buffer.slice(offset, offset + length)}
        }
      },
      hash: {createHash(name) {
        const digest = createHash(name)
        return {update: bytes => digest.update(new Uint8Array(bytes)), digest: () => digest.digest('hex')}
      }},
      fs: {OpenMode: {}, open, lstat: async () => ({...stat}), stat: async () => ({...stat}),
        close: async file => assert.ok(handles.delete(file.fd)), fsync: noop,
        write: async (_, bytes) => { s.writes++; return bytes.byteLength },
        read: async (_, bytes, {offset, length}) => {
          s.checksums++
          new Uint8Array(bytes).set(code.subarray(offset, offset + length))
          if (s.corrupt) new Uint8Array(bytes)[length - 1] ^= 1
          s.onRead?.()
          return length
        }},
      supportsRapid: () => true, reuseOriginal: async () => { s.rapid++; return '' },
      sendFile: async session => {
        s.sends++
        session.sent = !!s.submitted
        if (s.reserved) session.reservation = md5
        if (s.failure) throw new Error(s.failure)
        return md5
      }
    })
  CopyCache.prototype.create = async function(bytes) {
    this.fileIno = stat.ino
    CopyCache.reserved += bytes
    this.reserved = bytes
    return open()
  }
  CopyCache.prototype.checkDir = noop
  const source = new DriveCopy({}, 'uc', '0', row, true, current, target)
  const task = new UploadTask('1', target.platform, '0', source, '', current, UploadQueue.unconfirmed, '', '', target)
  task.journal = {confirmed: noop}
  task.credentials = noop
  task.openTarget = () => {
    const session = Object.create(UploadSession.prototype)
    return task.session = Object.assign(session, {binding: target, current, checkAccount: noop,
      copyVacancy: async () => true, close: noop, drive: {identify: async () => {
        s.checks++
        s.onIdentify?.()
        return s.target
      }}})
  }
  UploadQueue.jobs = [task]
  const run = async () => {
    task.start()
    await task.run(noop, noop, {acquire: async () => true, cancel: noop, stopGroup: noop, release: noop})
    assert.equal(handles.size, 0)
    assert.equal(s.pins, 0)
  }
  return {s, row, source, task, run, timers, stat, CopyCache, UploadQueue}
}

test('only a failed, uncommitted upload can consume one full verified relay on explicit retry', async () => {
  const {s, source, task, run, timers, CopyCache} = state()
  await run()
  assert.equal(task.snapshot().error, 'network')
  assert.equal(source.cached, true)
  assert.equal([...timers.values()][0], 300000)
  s.failure = ''
  await run()
  assert.equal(task.finished, true)
  assert.equal(source.cached, false)
  assert.equal(CopyCache.held.size, 0)
  assert.equal(timers.size, 0)
  assert.deepEqual(s.reads, [code.length, 4096])
  assert.deepEqual([s.tickets, s.rapid, s.writes, s.sends, s.checks], [2, 1, 1, 2, 1])
  assert.ok(s.checksums > 0)
})

test('identity, source, authorization and complete local bytes must all match before any second send', async () => {
  for (const change of [
    f => f.s.source = Symbol(), f => f.s.target = Symbol(), f => f.s.verified = false,
    f => f.row.downloadBlocked = true, f => f.row.modified++, f => f.row.md5 = '',
    f => f.s.denied = true, f => f.s.wrongPrefix = true, f => f.stat.ino++, f => f.stat.ctimeNs++,
    f => f.s.corrupt = true, f => f.s.onRead = () => f.task.stop('pause'),
    f => f.s.onClose = () => f.stat.ctimeNs++, f => f.task.account = {...f.source.target}
  ]) {
    const f = state()
    await f.run()
    assert.ok(f.source.cached)
    f.s.failure = ''
    change(f)
    await f.run()
    assert.deepEqual([f.s.sends, f.s.rapid, f.s.writes], [1, 1, 1], String(change))
    if (f.stat.ino > 1n || f.stat.ctimeNs > 1n || f.s.corrupt) {
      assert.equal(f.task.snapshot().error, 'copy-changed')
      assert.equal(f.task.snapshot().retryable, false)
    }
    assert.equal(f.source.cached, false)
    assert.equal(f.timers.size, 0)
  }
})

test('never retain ambiguous, reserved, denied, unbound or non-personal copies', async () => {
  for (const change of [
    f => f.s.submitted = true, f => f.s.reserved = true, f => f.s.failure = 'refused',
    f => f.s.verified = false, f => f.task.journal = undefined,
    f => f.source.originalMd5 = '', f => f.source.share = {}, f => f.source.family = []
  ]) {
    const f = state()
    change(f)
    if (f.source.share || f.source.family) assert.equal(f.source.cacheable(f.source.target), false)
    else await f.run()
    assert.equal(f.source.cached, false)
    assert.equal(f.timers.size, 0)
    if (f.s.submitted) assert.ok(f.task.uncertain && !f.task.snapshot().retryable)
  }
})

test('pause, remove, account change, foreground loss and expiration release a failed relay', async () => {
  for (const end of [
    f => f.task.stop('pause'), f => f.task.stop('remove'), f => f.task.stop('account'),
    f => f.UploadQueue.lifecycle.onApplicationBackground(), f => [...f.timers.keys()][0]()
  ]) {
    const f = state()
    await f.run()
    assert.ok(f.source.cached)
    end(f)
    assert.equal(f.source.cached, false)
    assert.equal(f.timers.size, 0)
    assert.equal(f.CopyCache.held.size, 0)
  }
})

test('held bytes and count are bounded even when the foreground timer is delayed', () => {
  const {s, CopyCache} = state()
  const hold = size => {
    const cache = new CopyCache('')
    cache.initial = {size}
    return cache.hold(size, noop) && cache
  }
  const max = 512 * 1024 * 1024
  assert.ok(!hold(max + 1))
  const a = hold(max - 5)
  assert.ok(a && !hold(6))
  const b = hold(2)
  assert.ok(b && !hold(1))
  s.now = 0
  assert.ok(!a.take())
  s.now = 300010
  assert.ok(!b.take())
  assert.equal(CopyCache.held.size, 0)
})

test('an expired cache during destination checks cannot replay the rapid write', async () => {
  const f = state()
  await f.run()
  f.s.onIdentify = () => [...f.timers.keys()][0]()
  f.s.failure = ''
  await f.run()
  assert.ok(f.task.finished)
  assert.deepEqual(f.s.reads, [code.length, code.length])
  assert.equal(f.s.rapid, 1)
  assert.equal(f.timers.size, 0)
})

test('backgrounding a queued retry drops idle bytes without suppressing later cancellation', async () => {
  const f = state()
  await f.run()
  f.task.start()
  assert.equal(f.task.queued, true)
  f.UploadQueue.lifecycle.onApplicationBackground()
  assert.equal(f.source.cached, false)
  let cancelled = 0
  f.source.cancel = () => cancelled++
  f.task.stop('remove')
  assert.equal(cancelled, 1)
})
