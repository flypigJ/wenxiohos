// Only timing, in-memory counters and bytes of the source under test.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { loadDrive } from './support/drive.mjs'

const bytes = readFileSync(new URL('../entry/src/main/ets/cloud/uploads/UploadSession.ets', import.meta.url))
const tick = () => new Promise(resolve => setImmediate(resolve))
const hold = () => {
  let release
  const done = new Promise(resolve => {release = resolve})
  return {done, release}
}
function setup(env = {}) {
  return loadDrive(['uploads/UploadParts.ts'], ['UploadParts', 'partFailure'], env)
}
function owner() {
  return {submitted: false, stopped: false, valid: true, aborted: 0,
    check() {if (this.stopped) throw Error('cancel'); if (!this.valid) throw Error('account')},
    abortParts() {this.aborted++; this.stopped = true}}
}
function source(size) {
  return {size, reads: [], progress: [], async unchanged() {},
    async readPart(offset, length) {
      this.reads.push(offset)
      return bytes.buffer.slice(bytes.byteOffset + offset, bytes.byteOffset + offset + length)
    },
    uploading(done) {this.progress.push(done)}}
}

test('independent parts and ordinary sends share six slots, three per file, with FIFO cancellation', async () => {
  const {UploadParts} = setup()
  const start = hold(), files = [source(8), source(8)], active = [0, 0]
  let peak = 0
  const enter = async i => {
    active[i]++
    peak = Math.max(peak, active[0] + active[1])
    await start.done
    active[i]--
  }
  const jobs = files.map((file, i) => UploadParts.send(owner(), file, 1, () => enter(i)))
  await tick()
  assert.deepEqual(active, [3, 3])
  const queued = owner()
  const cancelled = UploadParts.once(queued, async () => assert.fail('cancelled form must not start'))
  const form = UploadParts.once(owner(), async () => {await enter(0); return 73})
  queued.stopped = true
  UploadParts.cancel(queued)
  await assert.rejects(cancelled, /cancel/)
  assert.equal(peak, 6)
  start.release()
  await Promise.all(jobs)
  assert.equal(await form, 73)
  for (const file of files) assert.deepEqual(file.reads, [0,1,2,3,4,5,6,7])
})

test('progress tracks each unique byte once across retries, sparse blocks and reversed replies', async () => {
  const waits = []
  const {UploadParts, partFailure} = setup({setTimeout(fn, ms) {waits.push(ms); fn()}})
  const first = hold(), file = source(26), seen = []
  const work = UploadParts.send(owner(), file, 10, async (index, data, progress) => {
    progress(1)
    if (index === 2) return
    seen.push(data)
    if (seen.length === 1) throw partFailure(503, 'Service Unavailable', '4')
    if (seen.length === 2) throw partFailure(502, '', '')
    await first.done
  }, {indexes: [0,2]})
  await tick()
  assert.equal(file.progress[0], 10)
  assert.equal(file.progress.at(-1), 25)
  first.release()
  await work
  assert.deepEqual(waits, [4000, 2000])
  assert.deepEqual(file.reads, [0,20])
  assert.equal(seen.length, 3)
  assert.ok(seen.every(data => data === seen[0]))
  assert.equal(file.progress.at(-1), file.size)
  assert.deepEqual(file.progress, [...file.progress].sort((a,b) => a - b))
})

test('hard failures cancel siblings, wait for settlement and never start another block', async () => {
  const {UploadParts} = setup()
  const gate = hold(), state = owner(), file = source(40), calls = []
  let settled = false
  const work = UploadParts.send(state, file, 10, async i => {
    calls.push(i)
    if (i === 1) throw Error('checksum')
    await gate.done
  }).finally(() => {settled = true})
  await tick()
  assert.equal(state.aborted, 1)
  assert.equal(settled, false)
  assert.equal(calls.includes(3), false)
  gate.release()
  await assert.rejects(work, /checksum/)
  assert.equal(file.progress.includes(40), false)
})

test('only definite temporary failures may retry, at most three attempts with full server delay', async () => {
  for (const [status, body, header, attempts, expected] of [
    [429, '', '3', 3, [3000,3000]], [429, '', '', 1, []], [429, '', '0', 1, []],
    [503, '503 Service Unavailable', '', 3, [1000,2000]], [503, 'denied', '1', 1, []],
    [503, '', 'bad', 1, []], [503, '', '36000', 1, []], [429, '', '1800', 1, []],
    [401, '', '', 1, []], [403, 'ExpiredToken', '1', 1, []], [408, '', '1', 3, [1000,2000]]
  ]) {
    let calls = 0
    const waits = []
    const {UploadParts, partFailure} = setup({setTimeout(fn, ms) {waits.push(ms); fn()}})
    await assert.rejects(UploadParts.send(owner(), source(10), 10, async () => {
      calls++
      throw partFailure(status, body, header)
    }))
    assert.equal(calls, attempts, String(status))
    assert.deepEqual(waits, expected)
  }
})

test('cancel, a changed account or a submitted result during backoff never starts another send', async () => {
  for (const event of ['cancel', 'account', 'submitted']) {
    let calls = 0, resume
    const {UploadParts, partFailure} = setup({setTimeout(fn) {resume = fn}})
    const state = owner()
    const work = UploadParts.send(state, source(10), 10, async () => {
      calls++
      throw partFailure(503, '', '')
    })
    await tick()
    if (event === 'cancel') {state.stopped = true; UploadParts.cancel(state)}
    else {
      if (event === 'account') state.valid = false
      if (event === 'submitted') state.submitted = true
      resume()
    }
    await assert.rejects(work)
    assert.equal(calls, 1)
  }
})
