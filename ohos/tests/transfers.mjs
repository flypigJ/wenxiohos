// Node 24. The download engine runs against simulated platform services. No external network.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import * as sys from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { randomUUID, createHash } from 'node:crypto'

const source = ['TransferModel.ts', 'Parallel.ets', 'WifiAccess.ets', 'DownloadSource.ets', 'RangePool.ets', 'RangeCheckpoint.ts', 'PlaybackWindow.ets', 'DriveRanges.ets', 'Queue.ets'].map(name =>
  sys.readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('hash', 'AccountStore', 'request', 'http', 'fs', 'util', 'setTimeout', 'clearTimeout', 'picker', 'rcp', 'connection', 'deviceInfo', 'setInterval', 'clearInterval',
  stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { checkedUrl, safeName, sliceAt, validResponse, rangeTotal, Queue, Phase, Download, sample, Parallel, DriveRanges, WifiAccess, RangePool, RangeRetries, PlaybackWindow, VerifiedRanges, SystemRangeBudget }')
const fs = {
  ...sys,
  accessSync: sys.existsSync,
  readTextSync: p => sys.readFileSync(p, 'utf8'),
  OpenMode: { READ_ONLY: sys.constants.O_RDONLY, CREATE: sys.constants.O_CREAT, READ_WRITE: sys.constants.O_RDWR,
    WRITE_ONLY: sys.constants.O_WRONLY, TRUNC: sys.constants.O_TRUNC },
  openSync: (p, mode) => {
    // Windows rejects O_TRUNC without O_CREAT. Emulate truncation on the same
    // descriptor so the picker fixture still requires an existing destination.
    const truncate = process.platform === 'win32' && (mode & sys.constants.O_TRUNC) !== 0
    const fd = sys.openSync(p, truncate ? mode & ~sys.constants.O_TRUNC : mode)
    if (truncate) sys.ftruncateSync(fd)
    return { fd }
  },
  open: (p, mode) => fs.openSync(p, mode),
  writeSync: (fd, bytes) => sys.writeSync(fd, bytes instanceof ArrayBuffer ? new Uint8Array(bytes) : bytes),
  write: (fd, bytes, options) => sys.writeSync(fd, new Uint8Array(bytes), 0, options.length ?? bytes.byteLength, options.offset),
  read: (fd, bytes, options) => sys.readSync(fd, new Uint8Array(bytes), 0, options.length, options.offset),
  copyFile: (src, dst) => sys.writeFileSync(dst, sys.readFileSync(src)),
  fsync: sys.fsyncSync,
  stat: sys.fstatSync,
  close: sys.closeSync,
  rename: sys.renameSync,
  unlink: sys.unlinkSync
}
function load(agent, http, picker, rcp, connection, timers = {}) {
  const wait = (fn, ms) => {
    if (ms === 60 || (rcp && ms >= 200 && ms < 1000) || (ms > 1000 && ms < 11000)) setImmediate(fn)
    return 1
  }
  const accounts = timers.accounts ?? {onRevoked(){},ownerId(){return ''},ownerAvailable(){return false}}
  const util = {generateRandomUUID: () => randomUUID(), TextEncoder: class {
    encodeInto(value) {return new TextEncoder().encode(value)}
  }}
  const hash={createHash(name){
    const digest=createHash(name)
    return {update:data=>digest.update(Buffer.from(data)),digest:()=>digest.digest('hex')}
  }}
  return factory(hash, accounts, { agent }, http, timers.files ?? fs, util,
    timers.timeout ?? wait, timers.clear ?? (() => {}), picker,
    rcp, connection, {sdkApiVersion:26}, (fn) => { timers.check = fn; return 42 }, () => { timers.check = null })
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
  await Queue.add('https://a/d.m3u8?t=secret', 'test.m3u8', { Authorization: 'Basic secret' },
    { id: 'group', title: 'dir', path: 'dir/test.m3u8' })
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
  assert.equal(restored.all()[1].batchId, 'group')
  assert.equal(restored.all()[1].relativePath, 'dir/test.m3u8')
  await restored.resume(restored.all()[1])
  await restored.remove(restored.all()[0])
  await restored.tick()
  assert.equal(first.status, 1)
  sys.writeFileSync(index, '{bad')
  const recovered = load(agent).Queue
  await recovered.init({ filesDir })
  assert.match(recovered.warning, /损坏/)
  assert.equal(recovered.all().length, 0)
})

test('range retry limits, backoff and recovery are based on verified progress', async () => {
  const delays = []
  const { RangeRetries, Download } = load(null, null, null, null, null, {
    timeout(fn, ms) { delays.push(ms); setImmediate(fn); return delays.length }
  })
  for (const [limit, advancing, attempts] of [[0, false, 0], [1, false, 1], [64, false, 2], [4, true, 4]]) {
    delays.length = 0
    const row = Object.assign(new Download(), {retryLimit: limit})
    let verified = 0, sent = 0
    const retry = new RangeRetries(row, () => verified)
    await assert.rejects(retry.request(0, async () => {
      sent++
      row.received += 10 // Partial bodies do not count as verified progress.
      if (advancing) verified++
      throw new Error('transient')
    }), /transient/)
    assert.equal(sent, attempts + 1)
    assert.equal(row.retries, attempts)
    assert.equal(delays.length, attempts)
    if (attempts) assert.ok(delays[0] >= 1800 && delays[0] <= 2000)
    assert.deepEqual(delays.slice(1), [5000, 10000, 10000].slice(0, Math.max(0, attempts-1)))
  }
  const row = new Download()
  const retry = new RangeRetries(row, () => 0)
  let sent = 0
  const wave = await Promise.allSettled(Array.from({length: 128}, (_, index) => retry.request(index, async () => {
    sent++
    throw new Error('transient')
  })))
  assert.ok(wave.every(entry => entry.status === 'rejected'))
  assert.equal(sent, 130)
  assert.equal(row.retries, 2)
})

test('public ranges respect server cooldowns, stop immediately on pause and can retry only transient replies', async () => {
  let status = 503, calls = 0, clears = 0
  let delayed = true, sleeping
  const http = { RequestMethod: {GET: 0}, HttpDataType: {ARRAY_BUFFER: 0}, createHttp() {
    return { destroy() {}, async request() {
      calls++
      return { responseCode: status, header: delayed ? {'Retry-After':'60'} : {} }
    } }
  } }
  const {Parallel, Download, RangePool} = load(null, http, null, null, null, {
    timeout(fn, ms) { sleeping = fn; return 77 },
    clear(id) { assert.equal(id, 77); clears++; sleeping = undefined }
  })
  const row = new Download(), url = 'http://public.example/file'
  const job = new Parallel(url, row)
  assert.equal(await job.start('unused'), false)
  assert.ok(job.preserve())
  assert.equal(row.rangeReason, 'limited')
  assert.ok(RangePool.cooling('http://public.example:80/other'))
  assert.ok(!RangePool.cooling('https://public.example/other'))
  assert.equal(await job.start('unused'), false)
  assert.equal(calls, 1)
  delayed = false
  const other = new Parallel('https://public.example/file', row)
  const work = other.start('unused')
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(typeof sleeping, 'function')
  await other.pause()
  assert.equal(await work, false)
  assert.equal(clears, 1)
  assert.equal(row.retries, 0)
  assert.equal(calls, 2)
  status = 429
  assert.equal(await other.start('unused'), false)
  assert.ok(other.preserve())
  assert.equal(calls, 3)
  assert.equal(row.retries, 0)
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

function singleTask() {
  const State = { INITIALIZED: 0, RUNNING: 1, PAUSED: 2, COMPLETED: 3, FAILED: 4 }
  const task = {
    tid: 'one', status: 0, path: '', started: 0,
    async start() { task.status = 1; task.started++ },
    async pause() { task.status = 2 },
    async resume() { task.status = 1 }
  }
  const agent = {
    Action: { DOWNLOAD: 0 }, Network: { ANY: 0, WIFI: 1 }, Mode: { BACKGROUND: 0 }, State,
    create: async (ctx, cfg) => { task.path = cfg.saveas; task.config = cfg; return task },
    getTask: async () => task,
    show: async () => ({ progress: { state: task.status, processed: task.status === 3 ? 4 : 0, sizes: [4] } })
  }
  return {task, agent}
}

test('New jobs are submitted before the app can freeze timers and a stale poll cannot undo pause', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(),'wenxi-pause-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const {task, agent} = singleTask()
  const {Queue, Phase} = load(agent)
  await Queue.init({filesDir})
  await Queue.add('https://example.org/data','data')
  assert.equal(task.started, 1)
  const item = Queue.all()[0]
  const poll = Promise.withResolvers()
  const original = agent.show
  agent.show = async () => poll.promise
  const refresh = Queue.tick()
  await Queue.pause(item)
  assert.equal(task.status, 2)
  poll.resolve({progress:{state:1,processed:2,sizes:[4]}})
  await refresh
  assert.equal(item.phase, Phase.Paused)
  agent.show = original
  await Queue.resume(item)
  assert.equal(task.status, 1)
  await Queue.pause(item)
  task.status = 1
  await Queue.reconcile()
  assert.equal(item.phase, Phase.Running)
  task.status = 3
  sys.writeFileSync(task.path, 'data')
  await Queue.reconcile()
  assert.equal(item.phase, Phase.Done)
  assert.equal(Queue.verify(item), true)
  sys.truncateSync(task.path, 3)
  assert.equal(Queue.verify(item), false)
  assert.equal(item.phase, Phase.Invalid)
})

test('Pause racing with completion records the verified result instead of a spurious pause error', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(),'wenxi-finish-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const {task, agent} = singleTask()
  const {Queue, Phase} = load(agent)
  await Queue.init({filesDir})
  await Queue.add('https://example.org/data','data')
  const item = Queue.all()[0]
  task.pause = async () => {
    sys.writeFileSync(task.path, 'test')
    task.status = 3
    throw new Error('already complete')
  }
  await Queue.pause(item)
  assert.equal(item.phase, Phase.Done)
  assert.equal(item.received, 4)
})

test('Document export copies binary bytes and never truncates a destination if the source disappeared in the picker', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(),'wenxi-export-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const {task, agent} = singleTask()
  const destination = join(filesDir, 'existing')
  sys.writeFileSync(destination, 'abc123')
  let disappear = false
  const picker = { DocumentSaveOptions: class {}, DocumentViewPicker: class {
    async save(options) {
      assert.deepEqual(options.newFileNames, ['测试.bin'])
      if (disappear) sys.unlinkSync(task.path)
      return [destination]
    }
  }}
  const {Queue, Phase} = load(agent, null, picker)
  await Queue.init({filesDir})
  await Queue.add('https://example.org/data','测试.bin')
  const bytes = Buffer.from([0, 0x99, 0x80, 0xff])
  sys.writeFileSync(task.path, bytes)
  task.status = 3
  await Queue.reconcile()
  const item = Queue.all()[0]
  assert.equal(await Queue.exportFile(item), true)
  assert.deepEqual(sys.readFileSync(destination), bytes)
  disappear = true
  await assert.rejects(Queue.exportFile(item),/失效/)
  assert.equal(item.phase, Phase.Invalid)
  assert.deepEqual(sys.readFileSync(destination), bytes)
})

test('A small error document cannot complete a larger cloud download',async t=>{
  const filesDir = sys.mkdtempSync(join(tmpdir(),'wenxi-size-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const {task,agent}=singleTask()
  const {Queue,Phase}=load(agent)
  await Queue.init({filesDir})
  await Queue.add('https://cdn.example.org/file','item.zip',{},undefined,8192)
  task.status=3
  sys.writeFileSync(task.path,'oops')
  await Queue.reconcile()
  assert.equal(Queue.all()[0].phase,Phase.Invalid)
  assert.equal(Queue.verify(Queue.all()[0]),false)
})

test('drive ranges enforce Wi-Fi, no redirects, matching identity and byte offsets, with single-task fallback', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-drive-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(18*1024*1024+53)
  for(let i=0;i<input.length;i++) input[i]=(i*17)%193
  for(const mode of ['ranges','noPool','wrongTag','wrongSize','ifRangeMiss','ignored','noVersion']){
    const {task,agent}=singleTask()
    agent.Mode.FOREGROUND=1
    const initial=agent.create
    const requests=[]
    let active=0, peak=0
    const removed=new Set()
    agent.remove=async tid=>{removed.add(tid)}
    agent.create=async(ctx,config)=>{
      if(config.mode===0) return initial(ctx,config)
      requests.push(config)
      const handlers={}
      return {tid:'piece-'+requests.length,on:(k,callback)=>{handlers[k]=callback},
        async start(){
          peak=Math.max(++active,peak)
          const {begins,ends}=config
          const data=input.subarray(begins,ends+1)
          await new Promise(done=>setTimeout(done,begins===8192?12:4))
          if(removed.has(this.tid)){active--;return}
          const etag=mode==='wrongTag' && begins>0 ? '"new"' : '"stable"'
          const headers=new Map([['Content-Range',['bytes '+begins+'-'+ends+'/'+(mode==='wrongSize'?input.length+1:input.length)]]])
          if(mode!=='noVersion') headers.set('ETag',[etag])
          sys.writeFileSync(config.saveas,data)
          handlers.response({statusCode:mode==='ignored'||mode==='ifRangeMiss'&&begins>0?200:206,headers})
          handlers.progress({processed:data.length})
          handlers.completed({processed:data.length})
          active--
        }}
    }
    const {Queue,Phase}=load(agent)
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    await Queue.init({filesDir,cacheDir:filesDir})
    Queue.configure(1,true,0,false,mode==='noPool'?256:4)
    await Queue.add('https://cdn.quark.cn/example','example.bin',{Cookie:'demo'},undefined,input.length,'quark')
    const job=Queue.fast.get('one')
    assert.ok(job)
    await job.work
    await new Promise(done=>setImmediate(done))
    assert.ok(requests.length>0)
    assert.ok(requests.every(c=>c.network===1 && !c.metered && !c.redirect && c.headers.Cookie==='demo'))
    assert.doesNotMatch(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8'),/https:|demo|Cookie/)
    assert.deepEqual(sys.readdirSync(filesDir),['transfers'])
    if(mode==='ranges'||mode==='noPool'){
      assert.equal(requests.length,4,mode+' must not use a system task per streaming buffer')
      assert.equal(peak,3)
      assert.ok(requests.slice(1).every(c=>c.headers['If-Range']==='"stable"'))
      assert.equal(Queue.all()[0].phase,Phase.Done)
      assert.ok(sys.readFileSync(task.path).equals(input))
      assert.equal(task.started,0)
    }else if(['wrongTag','wrongSize','ifRangeMiss'].includes(mode)){
      const row=Queue.all()[0]
      assert.equal(row.phase,Phase.Lost,mode)
      assert.equal(row.rangeReason,'version-changed')
      await Queue.resume(row)
      await Queue.tick()
      assert.equal(task.started,0)
      assert.equal(sys.existsSync(task.path),false)
      const {Queue:restart}=load(agent)
      await restart.init({filesDir,cacheDir:filesDir})
      assert.equal(restart.all()[0].phase,Phase.Lost)
      assert.equal(task.started,0)
    }else{
      await Queue.tick()
      assert.equal(task.started,1)
      assert.equal(Queue.all()[0].received,0)
      assert.equal(sys.existsSync(task.path+'.part'),false)
    }
  }
})

function wifiNetwork() {
  const state = { id: 0, wifi: 9, metered: false, vpn: false, pins: [] }
  return {state, NetBearType:{BEARER_VPN:3,BEARER_WIFI:1}, NetCap:{NET_CAPABILITY_NOT_METERED:11},
    getDefaultNetSync:()=>({netId:state.wifi}), getAppNetSync:()=>({netId:state.id}),
    getAllNetsSync:()=> (state.vpn ? [9,11] : [9]).map(netId=>({netId})),
    getNetCapabilitiesSync:({netId})=>({bearerTypes:[netId===9?1:3],networkCap:state.metered?[]:[11]}),
    async setAppNet(net){state.pins.push(net.netId);state.id=net.netId} }
}

test('system scheduling bounds verified interval repairs without parallel TCP retries',async()=>{
  const {DriveRanges,Download,RangeRetries}=load()
  for(const [lanes,reason,expected] of [[8,'interval',1],[32,'interval',2],[64,'interval',4],[64,'transient',1]]){
    const state=Object.assign(new Download(),{total:500000,expectedSize:500000,retryLimit:2})
    const job=new DriveRanges(null,{},state,lanes)
    job.validator='"same"'
    job.systemLanes=lanes
    job.retry=new RangeRetries(state,()=>job.done)
    const attempted=new Set()
    let active=0,peak=0
    job.scheduledRange=async (_fd,index,piece)=>{
      const start=(index+1)*1000
      assert.deepEqual(piece,{first:start,last:start+999})
      if(!attempted.has(index)){
        attempted.add(index)
        if(reason==='transient')throw new Error('transient')
        job.accepts({statusCode:206,headers:new Map([
          ['content-range',['bytes '+(start+100)+'-'+piece.last+'/500000']],['etag',['"same"']]])},piece)
        throw new Error('mismatched range was accepted')
      }
      peak=Math.max(peak,++active)
      await new Promise(done=>setImmediate(done))
      active--
    }
    const count=Math.min(lanes,19)
    await Promise.all(Array.from({length:count},(_,i)=>job.fetch(0,i,{first:(i+1)*1000,last:(i+2)*1000-1})))
    assert.equal(peak,expected,lanes+' '+reason)
    assert.equal(state.retries,count)
    assert.equal(job.complete.size,0)
  }
})

test('system scheduling cancels every outstanding repair timer before a pause can issue more requests',async()=>{
  const timers=new Map()
  let calls=0,id=0
  const {DriveRanges,Download,RangeRetries}=load(null,null,null,null,null,{
    timeout(fn){timers.set(++id,fn);return id},clear(i){timers.delete(i)}
  })
  const state=Object.assign(new Download(),{total:500000,expectedSize:500000,retryLimit:2})
  const job=new DriveRanges(null,{},state,64)
  job.validator='"same"'
  job.systemLanes=64
  job.retry=new RangeRetries(state,()=>job.done)
  job.scheduledRange=async()=>{calls++;throw new Error('wrong-interval')}
  const pending=Promise.allSettled(Array.from({length:19},(_,i)=>job.fetch(0,i,{first:100,last:999})))
  await new Promise(done=>setImmediate(done))
  assert.equal(timers.size,4)
  job.retry.cancel()
  assert.ok((await pending).every(p=>p.status==='rejected'))
  assert.equal(timers.size,0)
  assert.equal(calls,19)
  assert.equal(state.retries,0)
})

test('system scheduling reissues one refused interval only for the same confirmed entity',async()=>{
  for(const mode of ['offset','persistent','tag','total','encoding','disabled','malformed','status']) {
    const {DriveRanges,Download,RangeRetries}=load()
    const state=new Download()
    state.total=state.expectedSize=500000
    state.retryLimit=mode==='disabled'?0:4
    const job=new DriveRanges(null,{},state,64)
    job.validator='"same"'
    job.retry=new RangeRetries(state,()=>job.done)
    let calls=0
    const piece={first:1000,last:1999}
    job.scheduledRange=async (_fd,index,span)=>{
      assert.equal(index,5)
      assert.deepEqual(span,piece)
      const correct=++calls>1&&mode!=='persistent'
      const interval=mode==='malformed'?'invalid':correct?'bytes 1000-1999/500000':
        mode==='total'?'bytes 1100-1999/400000':'bytes 1100-1999/500000'
      const reply={statusCode:mode==='status'?200:206,headers:new Map([
        ['content-range',[interval]],['etag',[mode==='tag'?'"new"':'"same"']],
        ['content-encoding',[mode==='encoding'?'gzip':'identity']]])}
      if(!job.accepts(reply,span))throw Error('invalid')
    }
    if(mode==='offset')await job.fetch(0,5,piece)
    else await assert.rejects(job.fetch(0,5,piece),/invalid/,mode)
    const retry=mode==='offset'||mode==='persistent'
    assert.equal(calls,retry?2:1,mode)
    assert.equal(state.retries,retry?1:0,mode)
    assert.equal(state.received,0)
    assert.equal(job.complete.size,0)
  }
})

test('system scheduling respects shared capacity, cancellation and FIFO admission', async()=>{
  const {SystemRangeBudget: budget}=load()
  const first={},waiting={},last={}
  const mib=1024*1024
  for(const [count,size] of [[8,8*mib],[64,mib/2]]){
    for(let n=0;n<count;n++)assert.equal(await budget.take(first,size),true)
    const blocked=budget.take(waiting,mib)
    let granted=false
    const next=budget.take(last,mib).then(value=>{granted=value})
    budget.cancel(waiting)
    assert.equal(await blocked,false)
    assert.equal(granted,false)
    budget.release(size)
    await next
    assert.equal(granted,true)
    budget.release(mib)
    for(let n=1;n<count;n++)budget.release(size)
    assert.equal(budget.bytes,0)
    assert.equal(budget.tasks,0)
  }
})

test('system scheduling shortens the tail and never requests a verified byte twice',async()=>{
  const {DriveRanges,Download}=load()
  const mib=1024*1024
  const state=new Download()
  state.total=state.expectedSize=315*mib+43
  const job=new DriveRanges(null,null,state,64)
  for(const [bound,want] of [[1,1],[4,4],[16,16],[64,64],[512,64]])assert.equal(job.agentLimit(bound),want)
  job.systemLanes=job.agentLimit(64)
  job.chooseBlock()
  const {probe,block}=job
  assert.equal(job.systemSpan(state.total-probe),mib)
  assert.equal(job.systemSpan(2*mib),block)
  const skip=[-1,1,7,38,501]
  for(const index of skip)job.complete.add(index)
  const seen=new Set(skip)
  let bytes=probe+(skip.length-1)*block
  job.save=async()=>{}
  job.fetch=async(fd,index,{first,last})=>{
    assert.equal(first,probe+index*block)
    assert.ok(last<state.total && last-first+1<=mib)
    assert.ok(last===state.total-1 || (last+1-probe)%block===0)
    for(let i=index;probe+i*block<=last;i++){
      assert.ok(!seen.has(i))
      seen.add(i)
    }
    bytes+=last-first+1
  }
  await Promise.all(Array.from({length:64},()=>job.worker(0)))
  assert.equal(job.failed,false)
  assert.equal(bytes,state.total)
  state.total=18*mib
  assert.equal(job.agentLimit(64),8)
})

test('Wi-Fi binding belongs to the pool, excludes metered links and VPNs, and restores only its own route', async () => {
  const net=wifiNetwork()
  const {WifiAccess}=load(null,null,null,{},net)
  for (const flag of ['metered','vpn']) {
    net.state[flag]=true
    assert.equal(await WifiAccess.acquire(),false)
    net.state[flag]=false
  }
  assert.deepEqual(await Promise.all([WifiAccess.acquire(), WifiAccess.acquire()]),[true,true])
  await WifiAccess.release()
  assert.equal(WifiAccess.valid(),true)
  assert.deepEqual(net.state.pins,[9])
  net.state.wifi=0
  assert.equal(WifiAccess.valid(),false)
  await WifiAccess.release()
  assert.deepEqual(net.state.pins,[9,0])
  net.state.wifi=9
  net.state.id=9
  assert.equal(await WifiAccess.acquire(),true)
  await WifiAccess.release()
  assert.deepEqual(net.state.pins,[9,0])
})

test('strict Wi-Fi checks cost on the same default route when the capability flag is absent',async()=>{
  for(const mode of ['unmetered','metered','changed','unknown','error','vpn','pinned','cell','empty','partial','paid']) {
    const net=wifiNetwork()
    net.state.vpn=mode==='vpn'
    if(mode==='pinned') net.state.id=83
    net.getNetCapabilitiesSync=({netId})=>({
      bearerTypes:[netId===11?3:mode==='cell'?0:1],
      networkCap:mode==='empty'?[]:['partial','paid'].includes(mode)?[12,16]:undefined
    })
    net.isDefaultNetMeteredSync=()=>{
      if(mode==='changed')net.state.wifi++
      if(mode==='error')throw Error('unavailable')
      if(mode==='unknown')return undefined
      return ['metered','paid'].includes(mode)
    }
    const ready=['unmetered','empty','partial'].includes(mode)
    const {WifiAccess}=load(null,null,null,{},net)
    assert.equal(WifiAccess.unmetered(),ready,mode)
    assert.equal(await WifiAccess.acquire(),ready,mode)
    if(ready){
      assert.equal(WifiAccess.valid(),true)
      net.isDefaultNetMeteredSync=()=>true
      assert.equal(WifiAccess.valid(),false)
      await WifiAccess.release()
    }
    assert.deepEqual(net.state.pins,ready?[9,0]:[],mode)
  }
})

test('strict Wi-Fi recovers the automatic budget only after successful binding and respects the memory ceiling',async()=>{
  for(const [automatic,initial,ceiling,want] of [[true,64,256,256],[true,64,512,512],[false,32,32,32]]){
    const net=wifiNetwork(), timers={}
    const service={createSession:()=>({cancel(){},close(){}})}
    const {RangePool}=load(null,null,null,service,net,timers)
    const pool=new RangePool('https://cdn.test/file',{},true,initial,automatic?64:0,()=>{},ceiling)
    assert.equal(pool.limit(),initial)
    assert.ok(await pool.open())
    timers.check()
    assert.equal(pool.limit(),want)
    net.state.metered=true
    timers.check()
    assert.equal(pool.disconnected,true)
    await pool.close()
  }
})

test('Quark fast and direct tickets keep separate automatic ceilings during route changes and resume',()=>{
  for(const [platform,fast,initial,expected] of [
    ['quark',true,512,64],['quark',false,64,512],['uc',true,64,512]
  ]){
    const net=wifiNetwork()
    const {DriveRanges,Download}=load(null,null,null,{},net,{files:{accessSync:()=>false}})
    const row=Object.assign(new Download(),{platform,fast,expectedSize:315*1024*1024,
      rangeMode:'auto',rangeLanes:initial})
    const job=new DriveRanges({},{url:'https://cdn.test/file'},row,initial)
    assert.equal(job.routeLimit('/mem/only'),expected)
    assert.equal(job.ceiling(),expected)
    row.received=8192
    net.state.metered=true
    assert.equal(job.routeLimit('/mem/only'),64)
    net.state.metered=false
    assert.equal(job.routeLimit('/mem/only'),expected)
    assert.equal(row.rangeLanes,expected)
  }
})

function observedRanges(mode='ok'){
  const total=8192+4*131072, blockers=[], starts=[]
  let size=0
  const files={
    OpenMode:{},accessSync:()=>false,async open(fd){return {fd}},async stat(){return {size}},
    async close(){},async fsync(){},async rename(){},writeSync(fd,data){return data.byteLength},
    async write(fd,data,{offset}){size=Math.max(size,offset+data.byteLength);return data.byteLength}
  }
  const api={Request:class {constructor(url,method,headers){this.headers=headers}},
    createSession({connectionConfiguration,requestConfiguration}) {
      assert.equal(connectionConfiguration.maxConnectionsPerHost,16)
      assert.equal(requestConfiguration.transfer.httpVersionSelectCallback(),'1.1')
      return {cancel(){},close(){},async fetch(req){
        const [first,last]=req.headers.Range.slice(6).split('-').map(Number)
        const i=starts.push(first)-1
        assert.equal(req.configuration.transfer.httpVersionSelectCallback(),'1.1')
        const events=req.configuration.tracing.httpEventsHandler
        const headers={'Content-Range':'bytes '+first+'-'+last+'/'+total}
        if(mode==='untrusted-date'){
          headers['Last-Modified']='Wed, 10 Jun 2026 12:34:56 GMT'
          if(!first)headers.Date='Wed, 10 Jun 2026 12:35:56 GMT'
        } else if(mode!=='missing')headers.ETag='"same"'
        if(mode==='refused'){
          events.onStatusCodeReceive(429)
          req.destination(new ArrayBuffer(last-first+2))
          throw Error('probe cancelled')
        }
        if(mode==='ok'&&i>2)await new Promise(resolve=>{blockers[i]=resolve})
        if(i%2)events.onHeaderReceive(headers)
        events.onStatusCodeReceive(206)
        if(!(i%2))events.onHeaderReceive(headers)
        req.destination(new ArrayBuffer(last-first+1))
        if(mode==='ok'&&i>0&&i<=2)await new Promise(resolve=>{blockers[i]=resolve})
        return {statusCode:206,headers,httpVersion:mode==='missing'?'2':'1.1',get timeInfo(){
          if(!req.configuration.tracing.collectTimeInfo || i===3)return undefined
          if(i===4)throw Error('unsupported getter')
          return {connectTimeMs:i===1?10:0,tlsHandshakeTimeMs:i===1?16:0}
        }}
      }}
    }}
  const {DriveRanges,Download}=load(null,null,null,api,wifiNetwork(),{files})
  const row=Object.assign(new Download(),{tid:'test',expectedSize:total,platform:'quark',rangeMode:'manual',
    rangeLanes:16,wifi:true,peakLanes:300,usedLanes:150,timedRanges:10,tlsRanges:8})
  const job=new DriveRanges({cacheDir:'/mem'},{url:'https://cdn.test/file?key=secret'},row,16)
  return {total,row,starts,blockers,run:()=>job.start('/mem/only')}
}

test('range diagnostics distinguish accepted payloads from admitted requests and measure only timed data ranges',async()=>{
  const {row,total,starts,blockers,run}=observedRanges()
  const result=run()
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(starts.length,5)
  assert.equal(row.activeLanes,4)
  assert.equal(row.peakLanes,4)
  assert.equal(row.usedLanes,2)
  blockers[1]();blockers[2]()
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(row.activeLanes,2)
  blockers[3]();blockers[4]()
  assert.equal(await result,true)
  assert.equal(row.received,total)
  assert.equal(row.activeLanes,0)
  assert.equal(row.usedLanes,2)
  assert.equal(row.httpVersion,'1.1')
  assert.equal(row.httpStatus,206)
  assert.equal(row.timedRanges,2)
  assert.equal(row.tlsRanges,1)
  assert.doesNotMatch(JSON.stringify(row),/secret|https:|cdn\.test/)
})

test('range diagnostics preserve missing-validator and oversized refusal reasons without counting failed probes',async()=>{
  for(const [mode,reason,status,version] of [['missing','no-validator',206,'2'],['refused','limited',429,'']]){
    const {row,starts,run}=observedRanges(mode)
    assert.equal(await run(),false)
    assert.equal(row.rangeReason,reason)
    assert.equal(row.httpStatus,status)
    assert.equal(row.httpVersion,version)
    assert.equal(row.usedLanes,0)
    assert.equal(row.timedRanges,0)
    assert.equal(row.tlsRanges,0)
    assert.deepEqual(starts,[0])
  }
})

test('range diagnostics exclude payloads when the original strong date is no longer confirmed',async()=>{
  const {row,run}=observedRanges('untrusted-date')
  assert.equal(await run(),false)
  assert.equal(row.rangeReason,'version-changed')
  assert.equal(row.usedLanes,0)
  assert.equal(row.timedRanges,0)
  assert.equal(row.received,8192)
})

test('system ranges retry only confirmed timeouts and TCP faults, with no automatic retry on disconnect',async()=>{
  const Faults = {DISCONNECTED:0, TIMEOUT:16, FSIO:64, TCP:96, SSL:112, PROTOCOL:32}
  const State = {FAILED:4}
  for (const [faults, reason, retries] of [[16, 'transient', 1], [96, 'transient', 1], [0, 'offline', 0],
    [64, 'storage', 0], [112, 'request-failed', 0], [32, 'request-failed', 0]]) {
    const agent = {Faults, State, async show() {return {progress: {state: State.FAILED}, faults}}}
    const {DriveRanges, Download, RangeRetries} = load(agent)
    const row = Object.assign(new Download(), {total:16, retryLimit:1})
    const job = new DriveRanges({}, {url:'https://cdn.test/file'}, row, 8)
    const attempts = new RangeRetries(row, () => job.done)
    let sent = 0
    const task = {tid:'probe', on(event,fn){this[event]=fn}, async start(){sent++; this.failed()}}
    await assert.rejects(attempts.request(0, () => job.transfer(task, {first:0,last:7})),
      error => error.message === reason)
    assert.equal(sent, retries + 1)
    assert.equal(row.retries, retries)
    assert.equal(job.disconnected(), faults === Faults.DISCONNECTED)
    assert.equal(row.activeLanes, 0)
  }
})

test('system range diagnostics keep only numeric probe status and a recognized HTTP version',async()=>{
  const {DriveRanges,Download}=load(null)
  const row=Object.assign(new Download(),{total:16})
  const job=new DriveRanges({},{url:'https://cdn.test/file'},row,8)
  function task(tid,start,end,version){
    return {tid,on(event,handler){this[event]=handler},async start(){
      const headers=new Map([['Content-Range',['bytes '+start+'-'+end+'/16']],['ETag',['"v"']]])
      this.response({statusCode:206,version,headers})
      this.progress({processed:1})
      this.completed()
    }}
  }
  await job.transfer(task('probe',0,7,'HTTP/1.1'),{first:0,last:7})
  assert.equal(row.httpStatus,206)
  assert.equal(row.httpVersion,'1.1')
  assert.equal(row.usedLanes,0)
  await job.transfer(task('body',8,15,'HTTP/2'),{first:8,last:15})
  assert.equal(row.httpVersion,'1.1')
  assert.equal(row.usedLanes,1)
  assert.equal(job.receiving,0)
  await job.transfer(task('probe',0,7,'https://untrusted.test/?token'),{first:0,last:7})
  assert.equal(row.httpVersion,'')
})

function rangeService(input,mode='') {
  const trace={active:0, peak:0, seen:[], attempts:0}
  return {trace,Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
    createSession({connectionConfiguration, requestConfiguration:{transfer}}){
      assert.equal(transfer.autoRedirect,false)
      assert.equal(transfer.httpVersionSelectCallback(),'1.1')
      trace.cap=connectionConfiguration.maxConnectionsPerHost
      let closed=false
      return {
        cancel(){closed=true}, close(){closed=true},
        async fetch(req){
          const [start,end]=req.headers.Range.slice(6).split('-').map(Number)
          trace.seen.push(start)
          trace.peak=Math.max(++trace.active,trace.peak)
          assert.equal(req.headers.Cookie,'fixture-only')
          assert.equal(req.headers['Accept-Encoding'],'identity')
          if(start) assert.equal(req.headers['If-Range'],'"first"')
          try {
            await new Promise(done=>setImmediate(done))
            if(closed) throw new Error('closed')
            if(mode==='retry' && start===8192 && !trace.attempts++) return {statusCode:503}
            if(mode==='refused') return {statusCode:429}
            if(mode==='denied') return {statusCode:403}
            if(mode==='offline' && start>3*1024*1024) trace.disconnect?.()
            const mid=Math.floor((end+start)/2)
            for(const bytes of [input.subarray(start,mid),input.subarray(mid,end+1)]) {
              req.destination(Uint8Array.from(bytes).buffer)
            }
            const headers={ETag:[mode==='changed'&&start?'"second"':'"first"'],
              'Content-Range':'bytes '+start+'-'+end+'/'+(mode==='wrongSize'?input.length-1:input.length)}
            return {statusCode:mode==='ifRangeMiss'&&start?200:206,headers}
          }finally {trace.active--}
        }
      }
    }}
}

test('native range pool streams out of order, retries only transient errors and never publishes a mixed file', async t=>{
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-stream-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(18*1024*1024+37)
  for(let i=0;i<input.length;i++) input[i]=i%241
  for(const mode of ['retry','refused','denied','changed','ifRangeMiss','wrongSize','offline']){
    const net=wifiNetwork(), rcp=rangeService(input,mode), timers={}
    const {task,agent}=singleTask()
    agent.remove=async()=>{}
    const {Queue,Phase}=load(agent,null,null,rcp,net,timers)
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    const ctx={filesDir,cacheDir:filesDir}
    await Queue.init(ctx)
    Queue.configure(1,true,0,false,128)
    rcp.trace.disconnect=()=>{net.state.wifi=0;timers.check()}
    await Queue.add('https://cdn.quark.cn/fake?sig=fixture-only','fixture.bin',{Cookie:'fixture-only'},undefined,input.length,'quark')
    const job=Queue.fast.get('one')
    await job.work
    await new Promise(done=>setImmediate(done))
    const row=Queue.all()[0]
    assert.deepEqual(net.state.pins,[9,0])
    assert.equal(timers.check,null)
    assert.equal(task.started,0)
    assert.equal(rcp.trace.cap,128)
    if(mode==='retry'){
      assert.ok(rcp.trace.peak>16 && rcp.trace.peak<=128)
      assert.equal(row.retries,1)
      assert.equal(row.phase,Phase.Done)
      assert.ok(sys.readFileSync(task.path).equals(input))
      assert.equal(sys.existsSync(task.path+'.part.ranges'),false)
    }else if(mode==='offline'){
      assert.equal(row.phase,Phase.Paused)
      const record=sys.readFileSync(task.path+'.part.ranges','utf8')
      assert.doesNotMatch(record,/Cookie|https:|fixture-only/)
      const {pieces:completed,probe}=JSON.parse(record)
      assert.equal(probe,8192)
      assert.ok(completed.length>1 && completed.length<142)
      net.state.wifi=9
      const fresh=rangeService(input)
      const {Queue:restart}=load(agent,null,null,fresh,net)
      await restart.init(ctx)
      await restart.resume(restart.all()[0])
      await restart.fast.get('one').work
      await new Promise(done=>setImmediate(done))
      assert.equal(restart.all()[0].phase,Phase.Done)
      assert.ok(sys.readFileSync(task.path).equals(input))
      for(const p of completed) assert.ok(!fresh.trace.seen.includes(p<0?0:probe+p*131072))
    }else{
      if(!['changed','ifRangeMiss'].includes(mode)) assert.equal(rcp.trace.seen.length,1)
      assert.equal(row.phase,['changed','ifRangeMiss','wrongSize'].includes(mode)?Phase.Lost:Phase.Failed,mode)
      assert.equal(sys.existsSync(task.path),false)
      await Queue.remove(row)
      assert.equal(sys.existsSync(task.path+'.part.ranges'),false)
    }
  }
})

test('restoring an agent checkpoint skips verified bytes when streaming becomes available again', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-block-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(18*1024*1024+17)
  for(let i=0;i<input.length;i++) input[i]=i%211
  const target=join(root,'agent.part')
  const block=8*1024*1024
  const start=65536
  const partial=Buffer.from(input)
  partial.fill(0,start+block,start+2*block)
  sys.writeFileSync(target,partial)
  sys.writeFileSync(target+'.ranges',JSON.stringify({task:'job',version:'"first"',expected:input.length,block,pieces:[-1,0,2]}))
  const service=rangeService(input)
  const {DriveRanges,Download}=load(null,null,null,service,wifiNetwork())
  const item=new Download()
  item.tid='job'
  item.expectedSize=input.length
  const ranges=new DriveRanges({cacheDir:root},{url:'https://cdn.quark.cn/sample',headers:{Cookie:'fixture-only'}},item,256)
  assert.equal(await ranges.start(target),true)
  assert.equal(service.trace.seen.length,64)
  assert.ok(service.trace.seen.every(p => p>=start+block && p<start+2*block))
  assert.equal(item.received,input.length)
  assert.ok(sys.readFileSync(target).equals(input))
})

test('restoring a sparse streaming checkpoint coalesces only adjacent missing system ranges', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-fallback-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(18*1024*1024+17)
  for(let i=0;i<input.length;i++) input[i]=i%199
  const target=join(root,'stream.part')
  const block=128*1024
  const start=65536
  const pieces=[-1,0,6,71,143]
  const partial=Buffer.alloc(input.length)
  input.copy(partial,0,0,start)
  for(const n of pieces.slice(1)) input.copy(partial,start+n*block,start+n*block,start+(n+1)*block)
  sys.writeFileSync(target,partial)
  sys.writeFileSync(target+'.ranges',JSON.stringify({task:'job',version:'"first"',expected:input.length,block,pieces}))
  const {agent}=singleTask()
  const requests=[]
  agent.Mode.FOREGROUND=1
  agent.remove=async()=>{}
  agent.create=async(_ctx,config)=>{
    const {begins,ends}=config
    requests.push([begins,ends])
    const handlers={}
    return {tid:'piece-'+requests.length,on:(k,fn)=>{handlers[k]=fn},async start(){
      const headers=new Map([['Content-Range',['bytes '+begins+'-'+ends+'/'+input.length]],['ETag',['"first"']]])
      sys.writeFileSync(config.saveas,input.subarray(begins,ends+1))
      handlers.response({statusCode:206,headers})
      handlers.completed({processed:ends-begins+1})
    }}
  }
  const {DriveRanges,Download}=load(agent)
  const item=new Download()
  item.tid='job'
  item.expectedSize=input.length
  const ranges=new DriveRanges({cacheDir:root},{url:'https://cdn.quark.cn/sample',headers:{}},item,256)
  assert.equal(await ranges.start(target),true)
  assert.equal(item.received,input.length)
  assert.ok(sys.readFileSync(target).equals(input))
  assert.equal(requests.length,4)
  assert.deepEqual(requests,[[1,6],[7,71],[72,136],[136,143]].map(([a,b])=>[start+a*block,start+b*block-1]))
})

test('new Quark jobs use a small serialized probe and a bounded desktop-size Wi-Fi pool', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-policy-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(16*1024*1024+73,0x4d)
  for (const [platform,wifi,configured,policy,expected] of [
    ['quark',true,32,2,512],['quark',false,0,4,512],['uc',true,512,4,512],['quark',true,32,3,32]
  ]) {
    const folder=join(root,platform+'-'+policy+'-'+wifi)
    sys.mkdirSync(join(folder,'transfers'),{recursive:true})
    sys.writeFileSync(join(folder,'transfers','queue.json'),JSON.stringify({items:[],options:{
      driveConnections:configured,connectionPolicy:policy,wifi,limit:0,concurrency:1
    }}))
    const {task,agent}=singleTask(),service=rangeService(input)
    agent.remove=async()=>{}
    const {Queue,Phase}=load(agent,null,null,service,wifiNetwork())
    await Queue.init({filesDir:folder,cacheDir:folder})
    await Queue.add('https://cdn.test/file','sample.bin',{Cookie:'fixture-only'},undefined,input.length,platform)
    const job=Queue.fast.get('one')
    await job.work
    await new Promise(done=>setImmediate(done))
    assert.equal(service.trace.cap,expected)
    assert.equal(service.trace.seen[0],0)
    assert.equal(service.trace.seen[1],8192)
    assert.equal(Queue.all()[0].phase,Phase.Done)
    assert.ok(sys.readFileSync(task.path).equals(input))
  }
})

test('cancelling a queued pool does not wait for another download to release its slots', async () => {
  let unblock
  const gate=new Promise(resolve=>{unblock=resolve})
  let called=0
  const service={Request:class {},createSession:()=>({
    cancel(){},close(){},async fetch(){called++;await gate;return {statusCode:503}}
  })}
  const {RangePool}=load(null,null,null,service)
  const first=new RangePool('https://cdn.test/a',{},false,512)
  const next=new RangePool('https://cdn.test/b',{},false,512)
  await first.open()
  await next.open()
  const get=pool=>pool.get({first:0,last:0},'',()=>{},async()=>{}).catch(e=>e.message)
  const ahead=Array.from({length:512},()=>get(first))
  const pending=get(next)
  await new Promise(resolve=>setImmediate(resolve))
  try{
    assert.equal(called,512)
    next.cancel()
    const status=await Promise.race([pending,new Promise(resolve=>setImmediate(()=>resolve('blocked')))])
    assert.equal(status,'cancelled')
    assert.equal(called,512)
  }finally{
    unblock()
    await Promise.all(ahead.concat(pending))
    await first.close()
    await next.close()
  }
})

test('a transient system range failure preserves completed blocks across restart and publication failure', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-publish-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(18*1024*1024+17,0x5a)
  const block=8*1024*1024
  const probe=8192
  const file='task_example.bin'
  const path=join(root,'transfers',file)
  const ctx={filesDir:root,cacheDir:root}
  sys.mkdirSync(join(root,'transfers'))
  const taskFile=join(root,'transfers','queue.json')
  sys.writeFileSync(taskFile,JSON.stringify({items:[{
    tid:'one',phase:'已暂停',file,name:'example.bin',rangeLanes:4,received:probe+block,expectedSize:input.length,limit:0,wifi:false
  }],options:{concurrency:1}}))
  const part=path+'.part'
  sys.writeFileSync(part,input.subarray(0,probe+block))
  sys.writeFileSync(part+'.ranges',JSON.stringify({task:'one',version:'"first"',expected:input.length,probe,block,pieces:[-1,0]}))
  const {agent,task}=singleTask()
  task.config={url:'https://cdn.test/file',action:0,headers:{}}
  agent.Mode.FOREGROUND=1
  let transient=true,removal=true
  const requests=[]
  agent.remove=async tid=>{if(tid==='one' && removal) throw {code:21900002}}
  agent.create=async(_ctx,config)=>{
    const {begins,ends}=config
    requests.push([begins,ends])
    const handlers={}
    return {tid:'p'+requests.length,on:(k,fn)=>{handlers[k]=fn},async start(){
      if(transient){handlers.failed();return}
      const headers=new Map([['Content-Range',['bytes '+begins+'-'+ends+'/'+input.length]],['ETag',['"first"']]])
      sys.writeFileSync(config.saveas,input.subarray(begins,ends+1))
      handlers.response({statusCode:206,headers})
      handlers.completed({processed:ends-begins+1})
    }}
  }
  const {Queue,Phase}=load(agent)
  await Queue.init(ctx)
  const row=Queue.all()[0]
  const job=Queue.fast.get('one')
  await Queue.resume(row)
  await job.work
  await new Promise(done=>setImmediate(done))
  assert.equal(row.received,probe+block)
  assert.ok(sys.existsSync(part+'.ranges'))
  assert.ok(sys.existsSync(part))
  assert.equal(row.phase,Phase.Failed)
  transient=false
  const {Queue:retry}=load(agent)
  await retry.init(ctx)
  const again=retry.all()[0]
  const next=retry.fast.get('one')
  await retry.resume(again)
  await next.work
  await new Promise(done=>setImmediate(done))
  assert.equal(again.phase,Phase.Failed)
  assert.equal(again.received,input.length)
  assert.ok(sys.existsSync(part))
  assert.ok(sys.existsSync(part+'.ranges'))
  assert.ok(requests.every(([start])=>start>=probe+block))
  const count=requests.length
  removal=false
  const {Queue:finish}=load(agent)
  await finish.init(ctx)
  const complete=finish.all()[0]
  if(complete.phase===Phase.Failed) await finish.resume(complete)
  assert.equal(complete.phase,Phase.Done)
  assert.equal(sys.existsSync(part+'.ranges'),false)
  assert.equal(sys.existsSync(part),false)
  assert.ok(sys.readFileSync(path).equals(input))
  assert.equal(requests.length,count)
  assert.equal(task.started,0)
})

test('cloud drives download the original manifest without fetching media segments', async t => {
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-manifest-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  for (const platform of ['quark','baidu','aliyun']) {
    const filesDir=join(root,platform)
    sys.mkdirSync(filesDir)
    const {task,agent}=singleTask()
    const {Queue}=load(agent)
    await Queue.init({filesDir})
    await Queue.add('https://cdn.test/list.m3u8','original.m3u8',{},undefined,89,platform)
    assert.equal(task.started,1)
    assert.equal(Queue.hls.size,0)
    assert.equal(Queue.all()[0].expectedSize,89)
  }
})

test('revoking an account pauses only its unfinished transfers and never starts them from an unrelated account',async t=>{
  const filesDir=sys.mkdtempSync(join(tmpdir(),'wenxi-scope-'))
  t.after(()=>sys.rmSync(filesDir,{recursive:true,force:true}))
  const local='14850064-76e0-44f1-abff-000000000001'
  const {task,agent}=singleTask()
  const accounts={live:true, downloadId:()=>local, ownerAvailable:(platform,owner)=>
    platform==='quark'&&owner===local&&accounts.live,
    onRevoked:cb=>{accounts.revoke=cb}}
  const {Queue,Phase}=load(agent,null,null,null,null,{accounts})
  await Queue.init({filesDir})
  await Queue.add('https://cdn.test/demo','owned.bin',{Cookie:'private'},undefined,12,'quark',local)
  const row=Queue.all()[0]
  assert.equal(row.owner,local)
  assert.equal(task.started,1)
  accounts.revoke('quark','other')
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(task.status,1)
  accounts.live=false
  accounts.revoke('quark',local)
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(task.status,2)
  assert.equal(row.phase,Phase.Paused)
  await assert.rejects(Queue.resume(row),/账号/)
  const restart=load(agent,null,null,null,null,{accounts}).Queue
  await restart.init({filesDir})
  await assert.rejects(restart.resume(restart.all()[0]),/账号/)
  assert.equal(task.status,2)
  const raw=sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8')
  assert.doesNotMatch(raw,/Cookie|private|https:|account-name/)
})

test('a revoked login during agent creation cannot publish a new task',async t=>{
  const filesDir=sys.mkdtempSync(join(tmpdir(),'wenxi-owner-'))
  t.after(()=>sys.rmSync(filesDir,{recursive:true,force:true}))
  let current=true
  const {task,agent}=singleTask()
  let removed=0
  const create=agent.create
  agent.remove=async()=>{removed++}
  agent.create=async(...args)=>{current=false;return create(...args)}
  const {Queue}=load(agent)
  await Queue.init({filesDir})
  await assert.rejects(Queue.add('https://cdn.test/item','item.bin',{},undefined,81,'quark','',()=>current),/停止|账号/)
  assert.equal(removed,1)
  assert.equal(task.started,0)
  assert.equal(Queue.all().length,0)
})

test('a short UTF-8 index write never replaces the last complete queue', async t=>{
  const filesDir=sys.mkdtempSync(join(tmpdir(),'wenxi-index-'))
  t.after(()=>sys.rmSync(filesDir,{recursive:true,force:true}))
  const {agent}=singleTask()
  const {Queue}=load(agent)
  await Queue.init({filesDir})
  await Queue.add('https://cdn.test/item','示例文件.bin',{},undefined,81,'quark')
  const path=join(filesDir,'transfers','queue.json')
  const original=sys.readFileSync(path)
  const prior=fs.writeSync
  try {
    fs.writeSync=(fd,bytes)=>sys.writeSync(fd,Buffer.from(bytes).subarray(0,6))
    assert.equal(Queue.save(),false)
    assert.deepEqual(sys.readFileSync(path),original)
  }finally{fs.writeSync=prior}
})

test('signed range renewal drains old writers, rechecks ETag, keeps verified offsets and bounds retries',async t=>{
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-renew-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const input=Buffer.alloc(16*1024*1024+123)
  for(let i=0;i<input.length;i++)input[i]=i%173
  for(const mode of ['partial','different','changed','410','twice','same','cancel','wrong-size','rate-limit','date','restart','history']){
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    const net=wifiNetwork()
    const {agent,task}=singleTask()
    const active=new Set(),seen=[],renewed=[]
    let requests=0,signals=0,issued=0,pinnedAtCancel=0
    const service={
      Request:class {constructor(url,method,headers){Object.assign(this,{url,headers})}},
      createSession(){
        let closed=false
        const session={cancel(){closed=true},close(){closed=true;active.delete(session)},async fetch(req){
          const [first,last]=req.headers.Range.slice(6).split('-').map(Number)
          const fresh=!!req.headers.Referer || !!req.headers.referer
          if(fresh){
            assert.equal(req.headers.Cookie,undefined)
            assert.equal(req.headers.Referer??req.headers.referer,'https://disk.test/')
            renewed.push(first)
          }else{
            assert.equal(req.headers.Cookie,'old-secret')
            seen.push(first)
          }
          requests++
          await new Promise(resolve=>setImmediate(resolve))
          if(closed)throw new Error('cancelled')
          if(mode==='rate-limit')return {statusCode:429}
          if(mode==='twice'||mode==='history')return {statusCode:401}
          if(mode==='restart'&&fresh&&first)return {statusCode:429}
          if(!fresh&&mode==='410')return {statusCode:410}
          if(!fresh&&first>=8192+2*131072)return {statusCode:403}
          const tag=mode==='changed'&&fresh?'"second"':'"first"'
          const payload=Uint8Array.from(input.subarray(first,last+1))
          if(mode==='different'&&fresh)payload.fill(0x42)
          req.destination(payload.buffer)
          const headers={'Content-Range':'bytes '+first+'-'+last+'/'+input.length}
          if(mode==='date'){
            headers['Last-Modified']='Wed, 10 Jun 2026 12:34:56 GMT'
            headers.Date='Wed, 10 Jun 2026 12:35:56 GMT'
          }else headers.ETag=tag
          return {statusCode:206,headers}
        }}
        active.add(session)
        return session
      }
    }
    agent.remove=async()=>{}
    const {Queue,Phase}=load(agent,null,null,service,net)
    await Queue.init({filesDir,cacheDir:filesDir})
    Queue.configure(1,true,0,false,64)
    const original='https://cdn.test/original?auth=private'
    const release=Promise.withResolvers()
    const refresh=async (current,register)=>{
      register(()=>{pinnedAtCancel=net.state.id})
      issued++
      assert.equal(net.state.id,9)
      assert.equal(active.size,0)
      assert.equal(current(),true)
      signals++
      if(mode==='cancel')await release.promise
      if(mode==='same')return {url:original,headers:{Cookie:'old-secret'},bytes:input.length}
      if(mode==='history'&&issued===3)return {url:'https://media.test/new?auth=secret-1',headers:{referer:'https://disk.test/'},bytes:input.length}
      return {url:mode==='partial'?original:'https://media.test/new?auth=secret-'+issued,headers:{Referer:'https://disk.test/'},
        bytes:input.length+(mode==='wrong-size'?1:0)}
    }
    await Queue.add(original,'data.bin',{Cookie:'old-secret'},undefined,input.length,'quark','',()=>true,refresh)
    const job=Queue.fast.get('one')
    const row=Queue.all()[0]
    if(mode==='cancel'){
      for(let i=0;i<60&&!signals;i++)await new Promise(resolve=>setImmediate(resolve))
      assert.equal(signals,1)
      await Queue.pause(row)
      assert.equal(pinnedAtCancel,9)
      release.resolve()
    }
    await job.work
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(active.size,0)
    assert.equal(task.started,0)
    assert.equal(net.state.id,0)
    assert.equal(issued,['twice','history'].includes(mode)?2:['rate-limit','date'].includes(mode)?0:1,mode)
    assert.equal(signals,issued)
    assert.doesNotMatch(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8'),/https:|private|secret|Cookie|Referer/)
    if(['partial','410','different'].includes(mode)){
      assert.equal(row.phase,Phase.Done,mode)
      const expected=mode==='different'?Buffer.alloc(input.length,0x42):input
      assert.ok(sys.readFileSync(task.path).equals(expected))
      if(mode==='different')assert.ok(renewed.includes(0)&&renewed.includes(8192))
      if(mode==='partial'){
        assert.ok(seen.includes(0))
        assert.ok(!renewed.includes(0)&&!renewed.includes(8192))
      }
      assert.equal(Queue.sources.size,0)
    }else{
      assert.equal(row.phase,mode==='cancel'?Phase.Paused:mode==='changed'?Phase.Lost:Phase.Failed,mode)
      if(mode==='changed')assert.equal(row.rangeReason,'version-changed')
      if(mode==='twice')assert.equal(requests,3)
      if(mode==='history'){
        await Queue.resume(row)
        await job.work
        assert.equal(issued,3)
        assert.equal(requests,3)
        assert.equal(row.phase,Phase.Failed)
      }
      if(mode==='restart'){
        assert.equal(row.sourceExpired,true)
        assert.equal(row.received,8192)
        assert.ok(sys.existsSync(task.path+'.part.ranges'))
        const {Queue:restart}=load(agent,null,null,service,net)
        await restart.init({filesDir,cacheDir:filesDir})
        const before=requests
        await restart.resume(restart.all()[0])
        assert.equal(restart.all()[0].phase,Phase.Lost)
        assert.equal(requests,before)
        assert.equal(restart.fast.size,0)
        assert.equal(task.started,0)
        assert.ok(sys.existsSync(task.path+'.part.ranges'))
      }
      if(['cancel','wrong-size','same','rate-limit','date'].includes(mode))assert.equal(renewed.length,0)
      assert.equal(sys.existsSync(task.path),false)
      await Queue.remove(row)
      assert.equal(Queue.sources.size,0)
    }
  }
})

test('renewed Quark ranges follow the actual grant, retain the selected ordinary budget and preserve verified offsets',async t=>{
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-reauth-ranges-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const bytes=315*1024*1024
  for(const [mode,global,fast,direct,expected] of [
    ['auto',32,0,0,512],['manual',64,32,128,128],['inherit',32,128,-1,32],['disabled',0,64,16,16],
    ['stay',32,64,128,64],['partial',0,0,0,512],['upgrade',0,64,32,0],['twice',0,64,128,128]
  ]){
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    const accounts={onRevoked(){},ownerAvailable:()=>true,downloadId:()=>'local'}
    const {agent,task}=singleTask(), net=wifiNetwork()
    const sessions=[],requests=[],permissions=[]
    const rcp={Request:class {constructor(url,method,headers){Object.assign(this,{url,headers})}},
      createSession(config){
        const pass=sessions.push(config.connectionConfiguration.maxConnectionsPerHost)
        let closed=false
        return {cancel(){closed=true},close(){closed=true},async fetch(req){
          const [first,last]=req.headers.Range.slice(6).split('-').map(Number)
          requests.push({pass,first,last,validator:req.headers['If-Range']})
          if(mode==='partial'&&pass===1&&first<=8192){
            const headers={ETag:'"stable"','Content-Range':'bytes '+first+'-'+last+'/'+bytes}
            const events=req.configuration.tracing.httpEventsHandler
            events.onStatusCodeReceive(206)
            events.onHeaderReceive(headers)
            req.destination(new ArrayBuffer(last-first+1))
            return {statusCode:206,httpVersion:'1.1',headers,timeInfo:{connectTimeMs:5,tlsHandshakeTimeMs:10}}
          }
          await new Promise(r=>setImmediate(r))
          if(closed)throw Error('cancelled')
          return {statusCode:pass===1||mode==='twice'&&pass===2?403:429,headers:{}}
        }}
      }}
    const {Queue}=load(agent,null,null,rcp,net,{accounts})
    await Queue.init({filesDir,cacheDir:filesDir})
    Queue.configure(1,true,0,false,global)
    Queue.setConnections('quark_fast',fast)
    Queue.setConnections('quark',direct)
    const url='https://cdn.quark.cn/original'
    const refresh=async (valid,register,allowFast)=>{
      permissions.push(allowFast)
      return {url:mode==='partial'?url:url+'?fresh='+permissions.length,
        bytes,headers:{Referer:'https://pan.quark.cn/'},fast:mode==='stay'||mode==='upgrade'}
    }
    await Queue.add(url,'task.bin',{Cookie:'initial'},undefined,bytes,'quark','local',()=>true,refresh,mode!=='upgrade')
    const job=Queue.fast.get('one'),row=Queue.all()[0]
    Queue.setConnections('quark',256)
    Queue.setConnections('',128)
    if(mode==='disabled')Queue.configureSources(false,false,true,true)
    await job.work
    assert.deepEqual(permissions,mode==='twice'?[true,false]:[!['disabled','upgrade'].includes(mode)],mode)
    assert.equal(row.fast,mode==='stay',mode)
    assert.equal(task.started,0)
    if(mode==='upgrade'){
      assert.deepEqual(sessions,[direct])
      assert.equal(row.rangeLanes,direct)
      continue
    }
    assert.equal(sessions.at(-1),expected,mode)
    assert.equal(row.rangeLanes,expected,mode)
    assert.equal(row.rangeMode,['partial','auto'].includes(mode)?'auto':'manual',mode)
    if(mode==='partial'){
      const next=requests.filter(req=>req.pass===2)
      assert.ok(next.length>0)
      assert.equal(Math.min(...next.map(req=>req.first)),8192+262144)
      assert.ok(next.every(req=>req.validator==='"stable"'))
      assert.equal(row.received,8192+262144)
      assert.equal(row.timedRanges+row.usedLanes+row.tlsRanges+row.rate,0)
      assert.equal(row.httpStatus,0)
      assert.equal(row.httpVersion,'')
    }
  }
})

test('a renewed single-lane Quark job completes only with the new grant and one active range',async t=>{
  const filesDir=sys.mkdtempSync(join(tmpdir(),'wenxi-reauth-single-'))
  t.after(()=>sys.rmSync(filesDir,{recursive:true,force:true}))
  const {agent,task}=singleTask(), initial=agent.create
  const input=Buffer.alloc(16*1024*1024+111,0x5a)
  input[8192]=1
  input[input.length-1]=2
  const issued=[]
  const ordinary='https://cdn.quark.cn/ordinary'
  agent.Mode.FOREGROUND=1
  agent.remove=async()=>{}
  agent.create=async(ctx,cfg)=>{
    if(cfg.mode!==agent.Mode.FOREGROUND)return initial(ctx,cfg)
    const events={}
    issued.push(cfg)
    return {tid:'piece'+issued.length,on(name,cb){events[name]=cb},async start(){
      const {begins,ends}=cfg
      const body=input.subarray(begins,ends+1)
      const headers=new Map([['Content-Range',['bytes '+begins+'-'+ends+'/'+input.length]],['ETag',['"ordinary"']]])
      await new Promise(r=>setImmediate(r))
      sys.writeFileSync(cfg.saveas,body)
      events.response({statusCode:206,headers,version:'1.1'})
      events.progress({processed:body.length})
      events.completed()
    }}
  }
  const accounts={onRevoked(){},ownerAvailable:()=>true,downloadId:()=>'local'}
  const {Queue,Phase}=load(agent,null,null,rangeService(input,'denied'),wifiNetwork(),{accounts})
  await Queue.init({filesDir,cacheDir:filesDir})
  Queue.configure(1,true,0,false,0)
  Queue.setConnections('quark',1)
  const refresh=async()=>({url:ordinary,headers:{Referer:'https://pan.quark.cn/'},bytes:input.length})
  await Queue.add('https://cdn.quark.cn/fast','task.bin',{Cookie:'fixture-only'},undefined,
    input.length,'quark','local',()=>true,refresh,true)
  await Queue.fast.get('one').work
  await new Promise(r=>setImmediate(r))
  const row=Queue.all()[0]
  assert.equal(row.phase,Phase.Done)
  assert.equal(row.fast,false)
  assert.equal(row.peakLanes,1)
  assert.equal(row.usedLanes,1)
  assert.equal(task.started,0)
  assert.deepEqual(issued.map(c=>c.begins),[0,8192,8192+8*1024*1024])
  assert.ok(issued.every(c=>c.url===ordinary&&c.network===1&&!c.metered&&
    c.headers.Cookie===undefined&&c.headers.Referer==='https://pan.quark.cn/'))
  assert.ok(sys.readFileSync(task.path).equals(input))
})

function renewableService(){
  const {agent}=singleTask()
  const all=[]
  agent.create=async(_,config)=>{
    const task={tid:'t'+all.length,status:0,processed:0,config,starts:0,removed:false,
      async setMaxSpeed(speed){this.limit=speed},
      on(type,listener){assert.equal(type,'response');this.receive=listener},
      off(type,listener){assert.equal(type,'response');if(this.receive===listener)this.receive=undefined},
      async start(){this.status=1;this.starts++},
      async pause(){this.status=2},
      respond(code){this.receive?.({statusCode:code});this.status=4}}
    all.push(task)
    return task
  }
  agent.getTask=async(_,tid)=>all.find(t=>t.tid===tid)
  agent.show=async tid=>{
    const task=await agent.getTask(null,tid)
    return {faults:2,progress:{state:task.status,processed:task.processed,sizes:[4]}}
  }
  agent.remove=async tid=>{(await agent.getTask(null,tid)).removed=true}
  return {agent,all}
}

test('empty Quark system reservations switch profiles atomically without bypassing speed or single-lane limits',async t=>{
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-reauth-system-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  const bytes=315*1024*1024
  for(const mode of ['direct','limited','single','rollback']){
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    const {agent,all}=renewableService()
    const accounts={onRevoked(){},ownerAvailable:()=>true,downloadId:()=>'local'}
    const {Queue}=load(agent,null,null,null,wifiNetwork(),{accounts})
    await Queue.init({filesDir,cacheDir:filesDir})
    Queue.configure(1,true,mode==='limited'?64:0,false,0)
    Queue.setConnections('quark_fast',1)
    Queue.setConnections('quark',mode==='single'?1:128)
    const renew=async()=>({url:'https://cdn.quark.cn/ordinary',headers:{},bytes})
    await Queue.add('https://cdn.quark.cn/fast','task.bin',{},undefined,bytes,'quark','local',()=>true,renew,true)
    const row=Queue.all()[0]
    assert.equal(row.rangeLanes,0)
    if(mode==='rollback')Queue.save=()=>false
    all[0].respond(403)
    await Queue.tick()
    for(let i=0;i<25&&row.busy;i++)await new Promise(done=>setImmediate(done))
    assert.equal(row.fast,mode==='rollback',mode)
    assert.equal(row.tid,mode==='rollback'?'t0':'t1',mode)
    assert.equal(all[0].removed,mode!=='rollback')
    assert.equal(all[1].removed,mode==='rollback')
    assert.equal(Queue.fast.has(row.tid),mode==='direct',mode)
    assert.equal(row.rangeLanes,mode==='direct'?128:0,mode)
    assert.equal(row.rangeReason,mode==='direct'?'':mode==='limited'?'rate-cap':'manual-single',mode)
    const saved=JSON.parse(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8')).items[0]
    assert.equal(saved.fast,row.fast)
    assert.equal(saved.rangeLanes,row.rangeLanes)
  }
})

test('system renewal only replaces a confirmed empty refused task and never touches an existing partial',async t=>{
  const root=sys.mkdtempSync(join(tmpdir(),'wenxi-renew-system-'))
  t.after(()=>sys.rmSync(root,{recursive:true,force:true}))
  for (const mode of ['denied','gone','file','progress','status','unknown','index','same','logout','limit']){
    const filesDir=join(root,mode)
    sys.mkdirSync(filesDir)
    const {agent,all}=renewableService()
    const {Queue,Phase}=load(agent)
    await Queue.init({filesDir})
    let calls=0
    const original='https://a.test/blob?auth=private'
    const refresh=async current=>{
      calls++
      assert.equal(current(),true)
      if(mode==='logout')throw Error('Do not show this secret')
      return mode==='same'?{url:original,headers:{Cookie:'private'},bytes:4}:
        {url:'https://next.test/d?sig=secret'+calls,headers:{Referer:'https://disk.test/'},bytes:4}
    }
    await Queue.add(original,'a.bin',{Cookie:'private'},undefined,4,'quark','',()=>true,refresh)
    const item=Queue.all()[0]
    const first=all[0],oldPath=Queue.path(item)
    if(mode==='file')sys.writeFileSync(oldPath,'b')
    if(mode==='progress')first.processed=1
    if(mode==='index')Queue.save=()=>false
    if(mode==='unknown')first.status=4
    else first.respond(mode==='status'?500:mode==='gone'?410:403)
    const poll=async()=>{
      await Queue.tick()
      for(let i=0;i<25&&item.busy;i++)await new Promise(done=>setImmediate(done))
    }
    await poll()
    if(['denied','gone','limit'].includes(mode)){
      assert.equal(calls,1)
      assert.equal(first.removed,true)
      assert.equal(first.receive,undefined)
      assert.equal(item.tid,'t1')
      assert.notEqual(Queue.path(item),oldPath)
      assert.deepEqual(all[1].config.headers,{Referer:'https://disk.test/'})
      assert.equal(all[1].config.overwrite,false)
      await poll()
      assert.equal(all[1].starts,1)
      if(mode==='limit'){
        all[1].respond(401);await poll();await poll()
        all[2].respond(410);await poll()
        assert.equal(item.phase,Phase.Failed)
        assert.equal(calls,2)
      }else{
        all[1].status=3
        all[1].processed=4
        sys.writeFileSync(Queue.path(item),'good')
        await poll()
        assert.equal(item.phase,Phase.Done)
        assert.equal(Queue.sources.size,0)
      }
    }else{
      assert.equal(item.phase,Phase.Failed,mode)
      assert.equal(first.removed,false)
      assert.equal(all.length,mode==='index'?2:1,mode)
      if(mode==='index')assert.equal(all[1].removed,true)
      assert.equal(calls,['index','same','logout'].includes(mode)?1:0,mode)
      assert.equal(Queue.path(item),oldPath)
      if(mode==='file')assert.equal(sys.readFileSync(oldPath,'utf8'),'b')
    }
    assert.doesNotMatch(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8'),/https:|private|secret|Cookie|Referer/)
  }
})

test('group summaries survive a restart and removal of their first task without retaining cloud grants',async t=>{
  const filesDir=sys.mkdtempSync(join(tmpdir(),'wenxi-group-'))
  t.after(()=>sys.rmSync(filesDir,{recursive:true,force:true}))
  const {agent}=renewableService()
  const {Queue}=load(agent)
  await Queue.init({filesDir})
  for(const part of ['A','B']){
    await Queue.add('https://a.test/blob','x.mp4',{},{
      id:'batch',title:'root',path:'root/'+part+'/x.mp4',safePath:['root',part,'x.mp4'],
      parents:[{grant:'secret'}]
    })
  }
  assert.equal(Queue.all()[1].batchStopped,true)
  Queue.finishBatch('batch',{added:2,stopped:false,failed:1,emptyPaths:[['root','empty']]})
  await Queue.remove(Queue.all()[1])
  const index=sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8')
  assert.doesNotMatch(index,/secret|grant|parents/)
  const {Queue:restored}=load(agent)
  await restored.init({filesDir})
  const [row]=restored.all()
  assert.equal(row.batchAdded,2)
  assert.equal(row.batchFailed,1)
  assert.equal(row.batchStopped,false)
  assert.deepEqual(row.batchEmptyPaths,[['root','empty']])
  assert.deepEqual(row.safePath,['root','B','x.mp4'])
})

test('failed Wi-Fi release retries, recovers later and respects another component taking over', async () => {
  for (const recovery of ['immediate', 'reconcile', 'acquire', 'external']) {
    const net = wifiNetwork()
    const { WifiAccess } = load(null, null, null, {}, net)
    let failures = recovery === 'immediate' ? 1 : 2
    const bind = net.setAppNet
    net.setAppNet = async value => {
      if (!value.netId && failures-- > 0) throw Error('network temporarily unavailable')
      await bind(value)
    }
    assert.equal(await WifiAccess.acquire(), true)
    await WifiAccess.release()
    assert.equal(WifiAccess.valid(), false)
    assert.equal(net.state.id, recovery === 'immediate' ? 0 : 9)
    if (recovery === 'external') net.state.id = 777
    if (recovery === 'acquire') {
      assert.equal(await WifiAccess.acquire(), true)
      await WifiAccess.recover()
      assert.equal(WifiAccess.valid(), true)
      await WifiAccess.release()
    }
    await WifiAccess.recover()
    assert.equal(net.state.id, recovery === 'external' ? 777 : 0)
    assert.equal(WifiAccess.previous, undefined)
    assert.deepEqual(net.state.pins, recovery === 'acquire' ? [9, 0, 9, 0] :
      recovery === 'external' ? [9] : [9, 0])
  }
})

test('stalled range tasks lose stale speed without inflating the next sample', async t => {
  const { Queue, Download, Phase, sample } = load(null)
  const item = Object.assign(new Download(), { phase: Phase.Running, rangeLanes: 8 })
  const MiB = 1048576
  let clock = 11000
  t.mock.method(Date, 'now', () => clock)
  sample(item, 8192, 10000)
  sample(item, 8192 + 5 * MiB, clock)
  clock = 12999
  await Queue.refresh(item)
  assert.equal(item.rate, 5 * MiB)
  clock = 13000
  await Queue.refresh(item)
  assert.equal(item.rate, 0)
  assert.equal(item.received, 8192 + 5 * MiB)
  clock = 15000
  sample(item, 8192 + 6 * MiB, clock)
  assert.equal(item.rate, MiB / 4)
  clock = 14000
  await Queue.refresh(item)
  assert.equal(item.rate, 0)
  sample(item, 8192 + 7 * MiB, clock)
  sample(item, 8192 + 8 * MiB, clock + 1000)
  assert.equal(item.rate, MiB)
})

test('playback reads contiguous verified extents, ignores sparse holes and expires cancelled seek demands', async t => {
  const root = sys.mkdtempSync(join(tmpdir(), 'wenxi-playing-'))
  t.after(() => sys.rmSync(root, { recursive: true, force: true }))
  const path = join(root, 'sample.mp4')
  const input = Buffer.from('abcdefghijklmnopqr')
  sys.writeFileSync(path + '.part', input)
  const { VerifiedRanges, PlaybackWindow } = load()
  const verified = new VerifiedRanges()
  verified.add(-1)
  verified.add(0)
  verified.add(2)
  let active = true
  const reader = new PlaybackWindow(path, input.length, verified, 4, 2, () => active, () => false)
  const current = () => true
  const read = async (...args) => Buffer.from(await reader.read(...args, current)).toString()
  assert.equal(await read(0, 18), 'abcdef')
  assert.equal(await read(3, 11), 'def')
  assert.equal(await read(10, 16), 'klmn')
  for (const [offset, length] of [[-1, 1], [0, 0], [18, 1], [0.1, 2], [4, Infinity]]) {
    await assert.rejects(read(offset, length), /invalid/)
  }
  let seeking = true
  const stale = Array.from({length: 4}, () => assert.rejects(reader.read(7, 1, () => seeking), /cancelled/))
  await assert.rejects(read(8, 1), /buffering/)
  seeking = false
  const next = read(7, 12)
  assert.equal(reader.priority(0, new Set()), 1)
  assert.equal(reader.priority(0, new Set([1])), 3)
  assert.equal(reader.priority(4, new Set()), undefined)
  verified.add(1)
  assert.equal(await next, 'hijklmn')
  await Promise.all(stale)
  assert.equal(reader.priority(0, new Set()), undefined)
  const pending = read(16, 2)
  active = false
  await assert.rejects(pending, /changed/)
  await assert.rejects(read(0, 1), /changed/)
  assert.equal(reader.waiting.length, 0)
})

test('seeking near EOF reuses the existing workers, never duplicates a slot and keeps playing after publication', async t => {
  const filesDir = sys.mkdtempSync(join(tmpdir(), 'wenxi-seek-'))
  t.after(() => sys.rmSync(filesDir, { recursive: true, force: true }))
  const input = Buffer.alloc(18 * 1024 * 1024 + 37)
  for (let i = 0; i < input.length; i++) input[i] = i % 239
  const { task, agent } = singleTask()
  agent.remove = async () => {}
  const rcp = rangeService(input)
  let epoch = 0, active = 'original'
  const accounts = {
    onRevoked() {}, ownerAvailable: () => true, downloadId: () => active,
    watching() { const version = epoch; return () => version === epoch }
  }
  const { Queue, Phase } = load(agent, null, null, rcp, wifiNetwork(), {accounts})
  await Queue.init({ filesDir, cacheDir: filesDir })
  Queue.configure(1, true, 0, false, 0)
  await Queue.add('https://cdn.test/fake', 'sample.mp4', {Cookie:'fixture-only'}, undefined, input.length, 'baidu', active)
  const row = Queue.all()[0]
  assert.equal(Queue.playback(row), undefined)
  const job = Queue.fast.get(row.tid)
  const flush = () => new Promise(resolve => setImmediate(resolve))
  for (let i = 0; i < 6 && !job.complete.has(-1); i++) await flush()
  assert.equal(row.phase, Phase.Running)
  assert.equal(Queue.playback({...row, file:'other.mp4'}), undefined)
  const stale = Queue.playback({...row})
  assert.equal(stale.valid(), true)
  active = 'second'
  epoch++
  assert.equal(Queue.playback(row), undefined)
  active = 'original'
  assert.equal(stale.valid(), false)
  const view = Queue.playback(row)
  assert.equal(view.bytes, input.length)
  const tail = await view.read(input.length - 10, 80, () => true)
  assert.deepEqual(Buffer.from(tail), input.subarray(-10))
  assert.ok(rcp.trace.seen.length < 60)
  assert.equal(task.started, 0)
  await job.work
  await flush()
  assert.equal(row.phase, Phase.Done)
  assert.equal(new Set(rcp.trace.seen).size, rcp.trace.seen.length)
  assert.equal(rcp.trace.seen.length, 1 + Math.ceil((input.length - 8192) / 131072))
  assert.equal(rcp.trace.cap, 8)
  assert.ok(rcp.trace.peak <= 8)
  assert.deepEqual(sys.readFileSync(task.path), input)
  assert.equal(view.valid(), true)
  assert.deepEqual(Buffer.from(await view.read(726, 20001, () => true)), input.subarray(726,20727))
  await Queue.remove(row)
  assert.equal(view.valid(), false)
  await assert.rejects(view.read(0, 4, () => true), /changed/)
})

test('system scheduling moves an interval repair onto the shared lane if TCP then fails',async()=>{
  const {RangeRetries,Download}=load()
  const state=Object.assign(new Download(),{retryLimit:2})
  const retry=new RangeRetries(state,()=>0)
  let active=0,peak=0
  await Promise.all(Array.from({length:4},(_,index)=>{
    let calls=0
    return retry.request(index,async()=>{
      if(++calls===1)throw Error('wrong-interval')
      if(calls===2)throw Error('transient')
      peak=Math.max(peak,++active)
      await new Promise(resolve=>setImmediate(resolve))
      active--
    },64)
  }))
  assert.equal(peak,1)
  assert.equal(state.retries,8)
})
