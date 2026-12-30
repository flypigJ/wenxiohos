import test from 'node:test'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code = ['cloud/ContentLinks.ts', 'transfers/Pan115Ticket.ets', 'media/OnlineReader.ets',
  'media/CloudPlayback.ets', 'transfers/TransferModel.ts', 'transfers/RangeCheckpoint.ts',
  'transfers/DriveRanges.ets', 'transfers/Queue.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('hash', 'util', 'rcp', 'request', 'WifiAccess', 'RangePool', 'RangeRetries',
  'fs', 'mimeOf', 'media', 'AccountStore', stripTypeScriptTypes(code, { mode: 'transform' }) +
  '\nreturn { Pan115Ticket, OnlineReader, CloudPlayback, DriveRanges, Queue, Download, Phase }')

const settle = () => new Promise(resolve => setImmediate(resolve))
const signed = 'https://dl.115cdn.com/file?c=1'
const headers = { Referer: 'https://115.com/' }
const State = { INITIALIZED: 0, RUNNING: 1, WAITING: 2, RETRYING: 3, PAUSED: 4, FAILED: 5, COMPLETED: 6 }

function load() {
  const queue = []
  const pools = []
  const hash = { createHash(type) {
    const digest = createHash(type)
    return { update: bytes => digest.update(new Uint8Array(bytes)), digest: () => digest.digest('hex') }
  } }
  const util = { TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } } }
  const rcp = {
    Request: class { constructor(url, method, headers) { this.url = url; this.headers = headers } },
    createSession: () => ({
      fetch(req) {
        return new Promise((resolve, reject) => queue.push({ req, reject, finish() {
          req.destination(new ArrayBuffer(1))
          resolve({ statusCode: 206, headers: { 'Content-Range': 'bytes 0-0/1', 'Content-Type': 'video/mp4' } })
        } }))
      },
      cancel(req) { req.cancelled = true },
      close() {}
    })
  }
  class Pool {
    static watchCopy() {return () => ''}
    constructor(url, headers, wifi, cap, metered, activity, maximum) { pools.push([cap, metered, maximum]) }
    async open() { return true }
    async close() {}
  }
  class Retry {
    cancel() {}
    request(index, send) { return send() }
  }
  const agent = { State }
  const store = { ownerAvailable: () => true }
  const api = factory(hash, util, rcp, { agent }, { unmetered: () => true }, Pool, Retry,
    { OpenMode: {}, open: async () => { throw Error('stop before storage') },
      accessSync: () => false, statSync: () => ({ size: 1 }) }, () => 'video/mp4',
    { LoadingRequestError: { LOADING_ERROR_SUCCESS: 0 } }, store)
  api.Queue.save = () => true
  api.Queue.schedule = () => {}
  return { ...api, agent, queue, pools, Retry, store }
}

test('only explicit 115 file limits apply and independent signed URLs do not share slots', () => {
  const { Pan115Ticket: Ticket } = load()
  for (const url of [signed + '#c=2', signed.replace('115cdn.com', '115cdn.com.invalid'),
    'https://115.com@other.invalid/a?c=1', 'https://115.com/a?c=0', 'https://115.com/a?src=c=1']) {
    assert.equal(Ticket.from(url), undefined)
  }
  assert.equal(Ticket.from('https://115.com/a?%63=%32&c=0').limit, 2)
  assert.equal(Ticket.from(signed + '&c=16').limit, 1)
  const first = Ticket.from(signed)
  const same = Ticket.from(signed.replace('dl.115cdn.com', 'DL.115CDN.COM:443'))
  const other = Ticket.from(signed + '&v=2')
  assert.equal(first.claim(), true)
  assert.equal(same.claim(), false)
  assert.equal(other.claim(), true)
  assert.ok(!JSON.stringify(first).includes(signed))
  first.release()
  other.release()
  assert.equal(Ticket.live.size, 0)
})

test('player handles and cross-drive reads share the allowance until a cancelled request actually settles', async () => {
  const { CloudPlayback, OnlineReader, Pan115Ticket, queue } = load()
  const player = new CloudPlayback(signed, headers, 1, 'mp4', assert.fail)
  const request = { url: player.local, respondHeader() {}, respondData: () => 1, finishLoading() {} }
  const first = player.open(request)
  const second = player.open(request)
  assert.ok(first > 0 && second > 0)
  player.read(first, 0, 1)
  player.read(second, 0, 1)
  // The native delegate yields before handing the first read to OnlineReader.
  await settle()
  assert.equal(queue.length, 1)
  const copy = new OnlineReader(signed, headers, true)
  const result = copy.read(1, 1, 0, '', true)
  await settle()
  assert.equal(queue.length, 1)
  player.release(second)
  player.release(first)
  assert.equal(queue[0].req.cancelled, true)
  await settle()
  assert.equal(queue.length, 1)
  queue[0].reject(Error('cancelled'))
  await settle()
  assert.equal(queue.length, 2)
  queue[1].finish()
  assert.equal((await result).total, 1)
  player.close()
  copy.close()
  assert.equal(Pan115Ticket.live.size, 0)
})

test('seek, close and queued cancellation never issue obsolete ranges or strand the next reader', async () => {
  const { OnlineReader, Pan115Ticket, queue } = load()
  const holder = Pan115Ticket.from(signed)
  holder.claim()
  const a = new OnlineReader(signed, headers, true)
  const b = new OnlineReader(signed, headers, true)
  const dropped = assert.rejects(a.read(1, 1, 0), /cancelled/)
  const replaced = assert.rejects(b.read(1, 1, 0), /cancelled/)
  a.close()
  const result = b.read(1, 1, 0)
  await Promise.all([dropped, replaced])
  assert.equal(queue.length, 0)
  holder.release()
  await settle()
  assert.equal(queue.length, 1)
  queue[0].finish()
  await result
  b.close()
  assert.equal(Pan115Ticket.live.size, 0)
})

test('range admission clamps automatic recovery, manual limits and renewed tickets without resizing checkpoints', async () => {
  const { Download, DriveRanges, pools } = load()
  const item = Object.assign(new Download(), { platform: 'pan115', rangeMode: 'auto', rangeLanes: 16,
    expectedSize: 64 * 1024 * 1024, name: '视频.mp4' })
  let url = signed
  const job = new DriveRanges({}, {}, item, 16, { url: () => url, headers: () => headers })
  const block = job.block
  await job.run('')
  assert.deepEqual(pools[0], [1, 1, 1])
  url = signed.replace('c=1', 'c=3')
  await job.run('')
  assert.deepEqual(pools[1], [3, 3, 3])
  assert.equal(job.block, block)
  assert.equal(item.rangeLanes, 16)
  item.rangeMode = 'manual'
  const manual = new DriveRanges({}, { url: signed, headers }, item, 4)
  await manual.run('')
  assert.deepEqual(pools[2], [1, 0, 1])
  item.name = '资料.zip'
  await manual.run('')
  assert.equal(manual.systemLanes, 1)
})

test('a paused range waiting for the same URL releases its reservation without starting a request', async () => {
  const { Pan115Ticket, DriveRanges, Download, Retry } = load()
  const gate = Pan115Ticket.from(signed)
  assert.equal(gate.claim(), true)
  const job = new DriveRanges({}, { url: signed, headers }, new Download(), 4)
  job.ticket = Pan115Ticket.from(signed)
  job.retry = new Retry()
  job.scheduledRange = assert.fail
  const paused = assert.rejects(job.fetch(0, 0, { first: 0, last: 0 }), /cancelled/)
  await job.pause()
  await paused
  gate.release()
  assert.equal(Pan115Ticket.live.size, 0)
})

test('a slot handed to an expired viewer or revoked owner cannot start any new request', async () => {
  const { Pan115Ticket, DriveRanges, Download, Retry, OnlineReader, queue, store } = load()
  const gate = Pan115Ticket.from(signed)
  gate.claim()
  let current = true
  const reader = new OnlineReader(signed, headers, true, () => current)
  const copy = assert.rejects(reader.read(1, 1, 0, '', true), /cancelled/)
  const row = Object.assign(new Download(), { platform: 'pan115', owner: 'a' })
  const job = new DriveRanges({}, { url: signed, headers }, row, 4)
  job.ticket = Pan115Ticket.from(signed)
  job.retry = new Retry()
  job.scheduledRange = assert.fail
  const range = assert.rejects(job.fetch(0, 0, { first: 0, last: 0 }), /cancelled/)
  current = false
  store.ownerAvailable = () => false
  gate.release()
  await Promise.all([copy, range])
  assert.equal(queue.length, 0)
  assert.equal(Pan115Ticket.live.size, 0)
})

test('two admitted segments keep a third read queued until the actual fetch settles', async () => {
  const { Pan115Ticket, DriveRanges, Download, Retry, OnlineReader, queue } = load()
  const url = signed.replace('c=1', 'c=2')
  const job = new DriveRanges({}, { url, headers }, new Download(), 4)
  job.ticket = Pan115Ticket.from(url)
  job.retry = new Retry()
  const running = []
  job.pool = { limit: () => job.ticket.limit, get: () => new Promise(resolve => running.push(resolve)) }
  const segments = [0, 1].map(index => job.fetch(0, index, { first: index, last: index }))
  const reader = new OnlineReader(url, headers, true)
  const read = reader.read(1, 1, 0)
  await settle()
  assert.equal(running.length, 2)
  assert.equal(queue.length, 0)
  running[0]()
  await settle()
  assert.equal(queue.length, 1)
  queue[0].finish()
  running[1]()
  await Promise.all([...segments, read])
  assert.equal(Pan115Ticket.live.size, 0)
})

test('a live whole-file OS task counts after cold start and never blocks queue polling or double-claims', async () => {
  const { Queue, Download, Pan115Ticket, agent, Phase } = load()
  const task = id => Object.assign(new Download(), { tid: id, platform: 'pan115', phase: Phase.Ready })
  const previous = task('a'), next = task('b')
  Queue.index.items = [previous, next]
  const started = []
  agent.show = async tid => ({ progress: { state: tid === 'a' ? State.RUNNING : State.INITIALIZED, sizes: [], processed: 0 } })
  agent.getTask = async (ctx, tid) => ({
    config: { url: signed }, start: async () => started.push(tid), pause: async () => {}
  })
  await Queue.refresh(previous)
  await Queue.refresh(previous)
  await Queue.start(next)
  assert.deepEqual(started, [])
  assert.equal(next.phase, Phase.Ready)
  await Queue.pauseOne(previous)
  await Queue.start(next)
  assert.deepEqual(started, ['b'])
  assert.equal(Pan115Ticket.from(signed).claim(), false)
  agent.show = async () => ({ progress: { state: State.FAILED, sizes: [], processed: 0 } })
  await Queue.refresh(next)
  assert.equal(Pan115Ticket.live.size, 0)
})

test('an unavailable running handle holds only one possible 115 slot and cannot monopolize the queue', async () => {
  const { Queue, Download, DriveRanges, Pan115Ticket, agent, Phase } = load()
  const task = (tid, platform = 'pan115') => Object.assign(new Download(), { tid, platform, phase: Phase.Ready })
  const prior = task('a'), next = task('b'), ranges = task('r'), unlimited = task('u'), other = task('d', 'baidu')
  ranges.rangeLanes = 4
  const job = new DriveRanges({}, { url: signed, headers }, ranges, 4)
  job.start = assert.fail
  Queue.fast.set(ranges.tid, job)
  Queue.index.items = [prior, next, ranges, unlimited, other]
  Queue.options().concurrency = 3
  const running = new Set([prior.tid])
  let unavailable = true
  agent.show = async tid => ({ progress: { state: running.has(tid) ? State.RUNNING : State.INITIALIZED, sizes: [], processed: 0 } })
  agent.getTask = async (ctx, tid) => {
    if (unavailable && tid === prior.tid) throw Error('service unavailable')
    return { config: { url: tid === unlimited.tid ? signed.replace('c=1', 'c=0') : signed },
      start: async () => running.add(tid), pause: async () => running.delete(tid) }
  }
  await Queue.tick(true)
  assert.deepEqual([...running], ['a', 'u', 'd'])
  assert.equal(prior.phase, Phase.Running)
  assert.match(prior.detail, /重试/)
  assert.equal(next.phase, Phase.Ready)
  assert.equal(ranges.phase, Phase.Ready)
  const wide = Pan115Ticket.from(signed.replace('c=1', 'c=3'))
  assert.ok(wide.claim() && wide.claim())
  assert.equal(wide.claim(), false)
  await Queue.pauseOne(other)
  await Queue.tick()
  assert.equal(wide.claim(), false)
  unavailable = false
  await Queue.tick()
  assert.equal(prior.detail, '')
  assert.ok(wide.claim())
  wide.release()
  wide.release()
  wide.release()
  assert.deepEqual([...running], ['a', 'u'])
  await Queue.pauseOne(prior)
  await Queue.tick()
  assert.deepEqual([...running], ['u', 'b'])
  await Queue.pauseOne(next)
  await Queue.pauseOne(unlimited)
  assert.equal(Pan115Ticket.live.size, 0)
})

test('a cold-start 115 claim wakes only after pause, removal, completion or failed binding', async () => {
  for (const end of ['pause', 'remove', 'complete', 'gone', 'mismatch']) {
    const { Queue, Download, Pan115Ticket, agent, Phase, OnlineReader, queue } = load()
    const item = Object.assign(new Download(), { tid: 'a', platform: 'pan115', phase: Phase.Running })
    Queue.index.items = [item]
    agent.show = async () => { throw Error('temporary') }
    await Queue.tick(true)
    const reader = new OnlineReader(signed, headers, true)
    const result = reader.read(1, 1, 0)
    const cancelled = new OnlineReader(signed + '&v=other', headers, true)
    const stopped = assert.rejects(cancelled.read(1, 1, 0), /cancelled/)
    cancelled.close()
    await settle()
    assert.equal(queue.length, 0, end)
    await stopped
    agent.getTask = async () => ({ tid: 'different', config: { url: signed }, pause: async () => {} })
    agent.remove = async () => {}
    if (end === 'pause') await Queue.pauseOne(item)
    else if (end === 'remove') await Queue.removeOne(item)
    else {
      agent.Action = { DOWNLOAD: 1 }
      agent.show = async () => {
        if (end === 'gone') throw Object.assign(Error('missing'), { code: 21900006 })
        return { tid: 'a', action: 1, progress: {
          state: end === 'complete' ? State.COMPLETED : State.RUNNING, sizes: [], processed: 1
        } }
      }
      if (end === 'mismatch') {
        Queue.originals = { valid: () => true }
        item.original = 'bound'
      }
      await Queue.tick()
    }
    await settle()
    assert.equal(queue.length, 1, end)
    queue[0].finish()
    await result
    reader.close()
    assert.equal(Pan115Ticket.live.size, 0)
    if (end === 'mismatch') {
      assert.equal(item.phase, Phase.Paused)
      assert.match(item.detail, /核对/)
    }
  }
})

test('binding a recovered URL is atomic and a late handle cannot revive a paused 115 task', async () => {
  for (const paused of [false, true]) {
    const { Queue, Download, Pan115Ticket, agent, Phase, OnlineReader, queue } = load()
    const item = Object.assign(new Download(), { tid: 'a', platform: 'pan115', phase: Phase.Running })
    Queue.index.items = [item]
    const task = { config: { url: signed }, pause: async () => {} }
    let bind
    agent.show = async () => ({ progress: { state: State.RUNNING, sizes: [], processed: 0 } })
    agent.getTask = async () => new Promise(resolve => { bind = resolve })
    const restoring = Queue.tick(true)
    const a = new OnlineReader(signed, headers, true)
    const b = new OnlineReader(signed + '&v=other', headers, true)
    const reads = [a.read(1, 1, 0), b.read(1, 1, 0)]
    await settle()
    assert.equal(queue.length, 0)
    agent.getTask = async () => task
    if (paused) await Queue.pauseOne(item)
    bind(task)
    await restoring
    await settle()
    if (!paused) {
      assert.deepEqual(queue.map(entry => entry.req.url), [signed + '&v=other'])
      await Queue.pauseOne(item)
      await settle()
    }
    assert.equal(item.phase, Phase.Paused)
    assert.equal(queue.length, 2)
    queue.forEach(entry => entry.finish())
    await Promise.all(reads)
    a.close()
    b.close()
    assert.equal(Pan115Ticket.live.size, 0)
    assert.equal(Queue.systemTickets.size, 0)
  }
})

test('documents and subtitle jobs invalidate a queued 115 read immediately on account change',async()=>{
  const file=name=>readFileSync(new URL('../entry/src/main/ets/media/'+name,import.meta.url),'utf8')
  const ui=file('Preview.ets').split('  build() {')[0]
    .replace(/@Component\s+export struct /,'class ').replace(/@(Prop|State) /g,'')+'\n}'
  const src=[ui,file('FolderCaptions.ets')].join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const {Pan115Ticket,OnlineReader,queue}=load()
  const {DocumentPreview,CaptionJob}=new Function('OnlineReader','pdfViewManager',
    stripTypeScriptTypes(src,{mode:'transform'})+'\nreturn {DocumentPreview,CaptionJob}')(OnlineReader,{PdfController:class{}})
  const gate=Pan115Ticket.from(signed)
  assert.ok(gate.claim())
  let current=true
  const doc=Object.assign(new DocumentPreview(),{title:'notes.txt',url:signed,headers,cloud:true,bytes:1,mime:'text/plain',valid:()=>current})
  const job=new CaptionJob(()=>current)
  const reading=doc.load()
  const caption=assert.rejects(job.read(async()=>({url:signed,headers,bytes:1}),1),/cancelled/)
  await settle()
  assert.equal([...Pan115Ticket.live.values()][0].waiting.length,2)
  current=false
  gate.release()
  await settle()
  assert.equal(queue.length,0)
  await Promise.all([reading,caption])
  assert.equal(doc.status,'预览已暂停')
  assert.equal(Pan115Ticket.live.size,0)
  job.close()
})
