// Simulate large sparse files by their length and verified offsets only.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const src = name => new URL('../entry/src/main/ets/transfers/' + name, import.meta.url)
const code = ['TransferModel.ts', 'RangeCheckpoint.ts', 'DriveRanges.ets']
  .map(name => readFileSync(src(name), 'utf8').replace(/^import .+$/gm, '').replace(/^export /gm, ''))
  .join('\n')
const create = new Function('fs', 'util', stripTypeScriptTypes(code, {mode:'transform'}) +
  '\nreturn { DriveRanges, Download }')
const probe = 8192, block = 131072, large = 32 * 1024 ** 3, tid = 'job-1', version = '"样本-1"'
const checkpoint = 'synthetic.ranges'

function fixture(total = large) {
  const files = new Map()
  const fs = {
    OpenMode: {},
    accessSync: path => files.has(path),
    statSync: path => ({ size: Buffer.byteLength(files.get(path)) }),
    readTextSync: path => files.get(path),
    async open(path) { return { fd: path } },
    async close() {}, async fsync() {},
    async rename(from, to) { files.set(to, files.get(from)); files.delete(from) },
    unlinkSync(path) { files.delete(path) },
    writeSync(fd, source) {
      const data = Buffer.from(source)
      files.set(fd, data.toString())
      return data.byteLength
    }
  }
  const { DriveRanges, Download } = create(fs, { TextEncoder: class {
    encodeInto(text) { return new TextEncoder().encode(text) }
  } })
  function job() {
    const item = new Download()
    item.tid = tid
    item.expectedSize = item.total = total
    const ranges = new DriveRanges({}, { url: 'https://example.test/?token=example',
      headers: { Cookie: 'sample-cookie' } }, item, 512)
    ranges.checkpoint = checkpoint
    return ranges
  }
  function restore(size = total) {
    const restored = job()
    restored.restore(size)
    return restored
  }
  return { job, restore, files, fs }
}

function mark(job, n) {
  job.complete.add(n)
  job.done += n === -1 ? job.probe : Math.min(job.block, job.item.total - job.probe - n * job.block)
}

test('32 GiB at 512 lanes saves new verified pieces past the old 16 GiB cutoff and preserves holes', async () => {
  const { job, files, restore } = fixture()
  const a = job()
  a.validator = version
  mark(a, -1)
  for (let i = 0; i < 130000; i++) mark(a, i)
  await a.save(1, true)
  const previous = files.get(checkpoint)
  for (let i = 130001; i < 262144; i++) if (i !== 240000) mark(a, i)
  await a.save(1, true)
  const b = restore()
  assert.equal(b.done, large - 2 * block)
  assert.equal(a.saved, b.done)
  assert.ok(previous && files.get(checkpoint) !== previous)
  assert.ok(Buffer.byteLength(files.get(checkpoint)) < 512)
  assert.doesNotMatch(files.get(checkpoint), /example|Cookie|token|https:|sample-cookie/)
  assert.equal(b.complete.has(130000), false)
  assert.equal(b.complete.has(240000), false)
  assert.equal(b.complete.has(262143), true)
  assert.equal(b.validator, version)
  assert.equal(b.check(206, 'identity', 'bytes 8192-139263/' + large, '"other"', '',
    { first:8192, last:139263 }), false)
  const seen = []
  b.pool = {}
  b.fetch = async (_fd, index, piece) => {
    seen.push([index, piece.first, piece.last])
    await new Promise(done => setImmediate(done))
    mark(b, index)
  }
  await Promise.all(Array.from({length:512}, () => b.worker(1)))
  assert.deepEqual(seen, [130000, 240000].map(n => [n, probe + block*n, probe + block*(n+1)-1]))
  assert.equal(b.done, large)
  await b.save(1, true)
  assert.equal(restore().done, large)
})

test('sparse 32 GiB coverage remains bounded even with every other block missing', async () => {
  const { job, files, restore } = fixture()
  const a = job()
  a.validator = version
  mark(a, -1)
  for (let n = 1; n < 262144; n += 2) mark(a, n)
  await a.save(1, true)
  assert.ok(Buffer.byteLength(files.get(checkpoint)) < 600000)
  const b = restore()
  assert.equal(b.done, a.done)
  assert.equal(b.complete.size, 131073)
  for (const n of [0,1,2,3,135094,135095,262142,262143]) assert.equal(b.complete.has(n), n%2 === 1)
  assert.equal(restore(large - 1).done, 0)
})

test('old 64 and 8 KiB probes restore unsorted verified pieces, including a short final block', async () => {
  for (const value of [undefined, 65536, 8192]) {
    const prefix = value ?? 65536
    const total = prefix + 207 * block + 23
    const { files, restore } = fixture(total)
    files.set(checkpoint, JSON.stringify({task:tid, version, expected:total, block, probe:value, pieces:[207,1,-1,0]}))
    const resumed = restore()
    assert.equal(resumed.done, prefix + 2 * block + 23)
    assert.equal(resumed.probe, prefix)
    assert.equal(resumed.complete.nextMissing(0), 2)
    assert.equal(restore(total-1).done, 0)
    mark(resumed, 2)
    await resumed.save(1, true)
    assert.deepEqual(JSON.parse(files.get(checkpoint)).pieces, [-1,0,1,2,207])
    assert.equal(restore().done, resumed.done)
  }
})

test('restored 8 MiB agent spans split to 128 KiB slots without expanding the verified prefix', async () => {
  const { files, restore } = fixture()
  const prefix = 65536
  const pieces = [-1, ...Array.from({length:4096}, (_,i) => i).filter(i => i !== 3999)]
  files.set(checkpoint, JSON.stringify({task:tid, version, expected:large, block:8388608, pieces}))
  const b = restore()
  b.pool = {}
  b.chooseBlock()
  assert.equal(b.block, block)
  assert.equal(b.probe, prefix)
  assert.equal(b.done, large - 8388608)
  assert.equal(b.complete.nextMissing(0), 3999 * 64)
  assert.equal(b.complete.nextMissing(4000 * 64), 262144)
  mark(b, 3999 * 64)
  await b.save(1, true)
  assert.equal(restore().done, b.done)
  assert.ok(Buffer.byteLength(files.get(checkpoint)) < 512)
})

test('wrong task, malformed versions, incompatible geometry and impossible offsets cannot restore progress', async () => {
  const { files, job, restore } = fixture()
  const old = { task:tid, version, expected:large, probe, block, pieces:[-1,2] }
  for (const change of [
    {task:'foreign'}, {expected:large-1}, {version:'W/"weak"'}, {version:'"a\nb"'},
    {version:'"https://example.test/?token=fixture"'}, {version:'"Cookie: copied"'},
    {probe:64}, {probe:null}, {block:block*2}, {pieces:[0]}, {pieces:[-1,-1]},
    {pieces:[-1,3,3]}, {pieces:[-1,0.25]}, {pieces:[-1,262144]}, {pieces:[-1,'2']},
    {pieces:[-1,-2]}, {pieces:null}, {pieces:[-1],runs:[0,1]}
  ]) {
    files.set(checkpoint, JSON.stringify({...old, ...change}))
    assert.equal(restore().done, 0, JSON.stringify(change))
  }
  files.set(checkpoint, JSON.stringify(old))
  assert.equal(restore(probe + 3*block - 1).done, 0)
  assert.equal(restore(probe + 3*block).done, probe+block)
  const a = job()
  a.validator = version
  for (let i = -1; i < 6000; i++) mark(a, i)
  await a.save(1, true)
  const valid = JSON.parse(files.get(checkpoint))
  for (const change of [
    {check:undefined}, {check:0}, {version:'"another"'}, {probe:65536}, {block:8388608},
    {runs:[]}, {runs:[0]}, {runs:[0,0]}, {runs:[0,6000]}, {runs:[1,6001]},
    {runs:[0,6001,0,2]}, {runs:[0,6001,-2,2]}, {runs:[0,6001,1,0.5]},
    {runs:[0,Number.MAX_SAFE_INTEGER]}, {runs:[0,6001,1,'1']}, {pieces:[-1]}
  ]) {
    files.set(checkpoint, JSON.stringify({...valid, ...change}))
    const b = restore()
    assert.equal(b.done, 0, JSON.stringify(change))
    assert.equal(b.validator, '')
    assert.equal(b.complete.size, 0)
  }
  for (const text of ['null', '[]', '{', ' '.repeat(2097153)]) {
    files.set(checkpoint, text)
    assert.equal(restore().done, 0)
  }
})

test('UTF-8 short write leaves the last checkpoint intact, cleans the temp file and permits retry', async () => {
  const { files, fs, job, restore } = fixture()
  const a = job()
  a.validator = version
  mark(a, -1)
  await a.save(1, true)
  const old = files.get(checkpoint)
  mark(a, 0)
  const write = fs.writeSync
  let attempted
  fs.writeSync = (fd, data) => {
    attempted = data
    const bytes = Buffer.from(data)
    files.set(fd, bytes.subarray(0, -1).toString())
    return bytes.length - 1
  }
  await a.save(1, true)
  assert.ok(attempted instanceof ArrayBuffer)
  assert.ok(attempted.byteLength - 1 > Buffer.from(attempted).toString().length)
  assert.equal(files.get(checkpoint), old)
  assert.equal(files.has(checkpoint + '.tmp'), false)
  assert.equal(restore().done, probe)
  assert.equal(a.saved, probe)
  fs.writeSync = write
  await a.save(1, true)
  assert.equal(restore().done, probe + block)
})

test('a worker finishing during fsync is included only in the next checkpoint', async () => {
  const { fs, job, restore } = fixture()
  const a = job()
  a.validator = 'Sun, 06 Nov 1994 08:49:37 GMT'
  mark(a, -1)
  let duringSync = true
  fs.fsync = async fd => {
    if (fd === 1 && duringSync) {
      duringSync = false
      mark(a, 0)
      await a.save(1, true)
    }
  }
  await a.save(1, true)
  assert.equal(restore().done, probe)
  await a.save(1, true)
  assert.equal(restore().done, probe + block)
})
