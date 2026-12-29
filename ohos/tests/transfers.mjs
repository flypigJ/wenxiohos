// Node 24. The download engine runs against simulated platform services. No external network.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import * as sys from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { randomUUID } from 'node:crypto'

const source = ['TransferModel.ts', 'Parallel.ets', 'DriveRanges.ets', 'Queue.ets'].map(name =>
  sys.readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('request', 'http', 'fs', 'util', 'setTimeout', 'clearTimeout', 'picker',
  stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { checkedUrl, safeName, sliceAt, validResponse, rangeTotal, Queue, Phase, Download, sample, Parallel, DriveRanges }')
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
  unlink: sys.unlinkSync
}
function load(agent, http, picker) {
  return factory({ agent }, http, fs, { generateRandomUUID: () => randomUUID() }, () => 1, () => {}, picker)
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
    create: async (ctx, cfg) => { task.path = cfg.saveas; return task },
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
  for(const mode of ['ranges','wrongTag','ignored','noVersion']){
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
          await new Promise(done=>setTimeout(done,begins===65536?12:4))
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
    Queue.configure(1,true,0,false,4)
    await Queue.add('https://cdn.quark.cn/example','example.bin',{Cookie:'demo'},undefined,input.length,'quark')
    const job=Queue.fast.get('one')
    assert.ok(job)
    await job.work
    await new Promise(done=>setImmediate(done))
    assert.ok(requests.length>0)
    assert.ok(requests.every(c=>c.network===1 && !c.metered && !c.redirect && c.headers.Cookie==='demo'))
    assert.doesNotMatch(sys.readFileSync(join(filesDir,'transfers/queue.json'),'utf8'),/https:|demo|Cookie/)
    assert.deepEqual(sys.readdirSync(filesDir),['transfers'])
    if(mode==='ranges'){
      assert.equal(peak,3)
      assert.equal(requests.length,4)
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
