// Node 24. The download engine runs against simulated platform services. No external network.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import * as sys from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { randomUUID } from 'node:crypto'

const source = ['TransferModel.ts', 'Parallel.ets', 'WifiAccess.ets', 'RangePool.ets', 'DriveRanges.ets', 'Queue.ets'].map(name =>
  sys.readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('request', 'http', 'fs', 'util', 'setTimeout', 'clearTimeout', 'picker', 'rcp', 'connection', 'deviceInfo', 'setInterval', 'clearInterval',
  stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { checkedUrl, safeName, sliceAt, validResponse, rangeTotal, Queue, Phase, Download, sample, Parallel, DriveRanges, WifiAccess, RangePool }')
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
    if (rcp && ms >= 200 && ms < 1000) setImmediate(fn)
    return 1
  }
  return factory({ agent }, http, fs, { generateRandomUUID: () => randomUUID() }, wait, () => {}, picker,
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
  for(const mode of ['ranges','noPool','wrongTag','ignored','noVersion']){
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
          const headers=new Map([['Content-Range',['bytes '+begins+'-'+ends+'/'+input.length]]])
          if(mode!=='noVersion') headers.set('ETag',[etag])
          sys.writeFileSync(config.saveas,data)
          handlers.response({statusCode:mode==='ignored'?200:206,headers})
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
              'Content-Range':'bytes '+start+'-'+end+'/'+input.length}
            return {statusCode:206,headers}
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
  for(const mode of ['retry','refused','denied','changed','offline']){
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
      if(mode!=='changed') assert.equal(rcp.trace.seen.length,1)
      assert.equal(row.phase,Phase.Failed,mode)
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
    ['quark',true,32,2,512],['quark',false,0,4,256],['uc',true,512,4,256],['quark',true,32,3,32]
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
