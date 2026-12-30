// Offline network fixtures. All file contents and platform requests stay in memory.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const source = ['TransferModel.ts', 'Parallel.ets', 'WifiAccess.ets', 'DownloadSource.ets', 'RangePool.ets', 'RangeCheckpoint.ts', 'DriveRanges.ets', 'Queue.ets']
  .map(name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('AccountStore', 'request', 'fs', 'util', 'rcp', 'connection',
  'deviceInfo', 'setInterval', 'clearInterval', 'setTimeout', 'clearTimeout',
  stripTypeScriptTypes(source, {mode:'transform'}) +
    '\nreturn { Queue, Phase, Download, WifiAccess, RangePool, DriveRanges, lanesFor }')

const bytes = 315 * 1024 * 1024, ctx = {filesDir:'/app', cacheDir:'/cache'}
const cdn = 'https://file.test/file?auth=private'
function fixture(network = {}, persisted, rcp = {}) {
  const files = new Map([['/app/transfers', '']])
  if (persisted) files.set('/app/transfers/queue.json', JSON.stringify(persisted))
  const fs = {
    OpenMode: {}, accessSync:p => files.has(p), readTextSync:p => files.get(p),
    statSync:p => ({size:files.get(p).length}), openSync:p => ({fd:p}),
    writeSync(p, b) { files.set(p, Buffer.from(b).toString()); return b.byteLength },
    fsyncSync(){}, closeSync(){}, unlinkSync:p => files.delete(p),
    renameSync(a,b){files.set(b,files.get(a)); files.delete(a)}
  }
  let id = 0
  const util = {generateRandomUUID:()=>String(++id),
    TextEncoder:class {encodeInto(text) { return new TextEncoder().encode(text) }}}
  const net = {id:9, bound:0, metered:false, vpn:false, ...network}
  const connection = {
    NetBearType:{BEARER_WIFI:1,BEARER_VPN:3}, NetCap:{NET_CAPABILITY_NOT_METERED:11},
    getDefaultNetSync() { if(net.error) throw Error('no network'); return {netId:net.id} },
    getAppNetSync:()=>({netId:net.bound}),
    getAllNetsSync:()=> (net.vpn?[net.id,11]:[net.id]).map(netId=>({netId})),
    getNetCapabilitiesSync:({netId})=>({bearerTypes:[netId===9 ? 1 : netId===11 ? 3 : 0], networkCap:net.metered ? [] : [11]})
  }
  const agent = {
    Action:{DOWNLOAD:0}, Mode:{BACKGROUND:0}, Network:{ANY:0,WIFI:1}, State:{INITIALIZED:1},
    state:1, configs:new Map(), async create(context,config) {
      const tid='id'+id
      this.configs.set(tid,config)
      return {tid}
    },
    async show(){return {progress:{state:this.state,processed:0,sizes:[]}}},
    async getTask(context,tid){return {config:this.configs.get(tid) ?? {action:0,url:cdn,network:0,headers:{}}}}
  }
  const timers = new Set()
  const read = factory({onRevoked(){},ownerAvailable:()=>true}, {agent}, fs, util, rcp, connection, {sdkApiVersion:26},
    f=>{timers.add(f);return f}, f=>timers.delete(f), f=>{setImmediate(f);return 1}, ()=>{})
  const {Queue,Phase} = read
  Queue.schedule=()=>{}
  Queue.start=async item=>{item.phase=Phase.Paused}
  async function add(platform, config=0, wifi=false, size=bytes, url=cdn, limit=0) {
    Queue.configure(1,wifi,limit,true,config)
    await Queue.add(url,'x.bin',{},undefined,size,platform)
    return Queue.all()[0]
  }
  return {...read,net,files,fs,agent,add,timers}
}

test('automatic presets use the actual unmetered network, independent of the Wi-Fi-only toggle', async () => {
  for (const [state,cap] of [[{},512],[{id:8},64],[{id:0},64],[{vpn:true},64],[{bound:10},64],
    [{metered:true},64],[{error:true},64]]) {
    const {Queue,add,net,agent}=fixture(state)
    await Queue.init(ctx)
    for (const [platform,wifi] of [['quark',false],['uc',true]]) {
      const item=await add(platform,0,wifi)
      assert.equal(item.rangeLanes,cap,JSON.stringify(state))
      assert.equal(item.rangeMode,'auto')
      assert.equal(agent.configs.get(item.tid).network,wifi?1:0)
      assert.equal(net.bound,state.bound??0)
    }
  }
})

test('manual limits survive, and a cloud task cannot fall through to the generic parallel toggle', async () => {
  const {Queue,add}=fixture()
  await Queue.init(ctx)
  const eight=await add('quark',8)
  assert.equal(eight.rangeLanes,8)
  assert.equal(eight.rangeMode,'manual')
  for (const [args,reason] of [
    [['quark',1],'manual-single'], [['quark',0,false,0],'unknown-size'],
    [['quark',0,false,1024],'small-file'], [['quark',0,false,bytes,'http://file.test/x'],'insecure-url'],
    [['uc',0,false,bytes,cdn,100],'rate-cap'], [['unknown'],'unsupported']
  ]) {
    const item=await add(...args)
    assert.equal(item.rangeLanes,0)
    assert.equal(item.rangeReason,reason)
    assert.equal(Queue.fast.has(item.tid),false)
  }
})

test('only providers with an upstream profile and precise sizes receive range workers', async () => {
  const {Queue,add}=fixture()
  await Queue.init(ctx)
  for (const [platform,cap] of Object.entries({pan123:64,c139:64,wopan:64,weiyun:64,tianyi:64,
    guangya:64,pan115:16,ilanzou:64,xunlei:8,pikpak:8,feijipan:8,aliyun:8,baidu:8,ctfile:8,github:8})) {
    assert.equal((await add(platform)).rangeLanes,cap,platform)
    assert.equal((await add(platform,0,false,0)).rangeLanes,0,platform)
  }
})

test('only a provably automatic paused task with no partial data may change its stored lane geometry', async () => {
  for (const [options,extra,partial,cap] of [
    [{}, {}, false,512],
    [{connectionPolicy:4,driveConnections:0}, {}, false,8],
    [{connectionPolicy:4,driveConnections:8}, {}, false,8],
    [{connectionPolicy:5,driveConnections:0}, {rangeMode:'manual'}, false,8],
    [{connectionPolicy:5,driveConnections:8}, {rangeMode:'auto'}, false,512],
    [{}, {received:8192}, false,8],
    [{}, {}, true,8]
  ]) {
    const file='id0_x.bin', tid='zero', phase='已暂停'
    const record={file,tid,phase,platform:'quark',activeLanes:4,expectedSize:bytes,rangeLanes:8,received:0,...extra}
    const {Queue,files}=fixture({}, {items:[record],options:{concurrency:1,...options}})
    const temp='/app/transfers/'+file+'.part'
    if (partial) {files.set(temp,'data');files.set(temp+'.ranges','checkpoint')}
    await Queue.init(ctx)
    const item=Queue.all()[0]
    assert.equal(item.phase,phase)
    assert.equal(item.rangeLanes,cap,JSON.stringify({options,extra,partial}))
    assert.equal(item.activeLanes,0)
    assert.equal(Queue.fast.get(tid).lanes,cap)
    if (partial) assert.equal(files.get(temp+'.ranges'),'checkpoint')
  }
})

function simulate(mode='ok') {
  const trace={starts:[],outstanding:0,max:0,bytes:0}
  const rcp={Request:class { constructor(url,method,headers) {this.headers=headers} },
    createSession({connectionConfiguration}) {
      trace.cap=connectionConfiguration.maxConnectionsPerHost
      return {cancel(){},close(){},
        async fetch(req) {
          const [first,last] = req.headers.Range.slice(6).split('-').map(Number)
          trace.starts.push(first)
          trace.max=Math.max(trace.max,++trace.outstanding)
          assert.equal(req.headers['Accept-Encoding'],'identity')
          if (first) assert.equal(req.headers['If-Range'],mode==='strong-date'?'Wed, 10 Jun 2026 12:34:56 GMT':'"version"')
          await new Promise(resolve=>setImmediate(resolve))
          trace.outstanding--
          const status=mode==='ignored'?200:mode==='denied'?403:mode==='limited'?429:206
          req.configuration?.tracing?.httpEventsHandler?.onStatusCodeReceive?.(status)
          if (status!==206) {
            req.destination(new ArrayBuffer(65536))
            throw Error('credentials must not appear in diagnostics')
          }
          const count=last-first+1
          req.destination(new ArrayBuffer(count))
          trace.bytes+=count
          const headers={'Content-Range':'bytes '+first+'-'+last+'/'+trace.total}
          if(mode==='weak') headers.ETag='W/"version"'
          else if(mode==='unconfirmed-date'||mode==='strong-date') {
            headers['Last-Modified']='Wed, 10 Jun 2026 12:34:56 GMT'
            headers.Date=mode==='strong-date'?'Wed, 10 Jun 2026 12:35:56 GMT':'Wed, 10 Jun 2026 12:35:55 GMT'
          } else if(mode==='duplicate') {
            headers.ETag='"version"'
            headers.etag='"other"'
          }
          else if(mode==='changed'&&first) headers.ETag='"other"'
          else headers.ETag='"version"'
          return {statusCode:206,headers}
        }
      }
    }}
  const model=fixture({},undefined,rcp)
  const {fs,files,Queue,Phase}=model
  fs.open=async p=>({fd:p})
  let size=0
  fs.stat=async()=>({size})
  fs.write=async(fd,data,{offset})=>{
    size=Math.max(size,offset+data.byteLength)
    return data.byteLength
  }
  fs.close=async()=>{}
  fs.fsync=async()=>{}
  fs.rename=async(a,b)=>fs.renameSync(a,b)
  Queue.publish=async item=>{item.phase=Phase.Done}
  trace.total=16*1024*1024+7
  return {...model,trace,async prepare() {
    await Queue.init(ctx)
    const item=await model.add('quark',0,false,trace.total)
    const job=Queue.fast.get(item.tid)
    return {item,job,run:()=>Queue.runParallel(item,job),record:()=>files.get('/app/transfers/queue.json')}
  }}
}

test('live activity counts admitted HTTP requests and clears after a complete exact transfer', async () => {
  const {trace,prepare,Phase}=simulate()
  const {item,run}=await prepare()
  const pending=run()
  for (let i=0; i<4; i++) await new Promise(resolve=>setImmediate(resolve))
  assert.ok(item.activeLanes>1)
  assert.equal(item.activeLanes,trace.outstanding)
  await pending
  assert.equal(item.phase,Phase.Done)
  assert.equal(item.activeLanes,0)
  assert.equal(item.peakLanes,trace.max)
  assert.equal(trace.bytes,trace.total)
  assert.equal(item.received,trace.total)
  assert.equal(new Set(trace.starts).size,trace.starts.length)
})

test('a sufficiently old origin date is sent back on every range when no entity tag is available', async()=>{
  const {prepare,Phase,trace}=simulate('strong-date')
  const {item,run}=await prepare()
  await run()
  assert.equal(item.phase,Phase.Done)
  assert.ok(trace.starts.length>1)
  assert.equal(trace.bytes,trace.total)
})

test('an automatic task rechecks its route when actually started',async()=>{
  const {net,trace,prepare,Phase}=simulate()
  const {item,run}=await prepare()
  assert.equal(item.rangeLanes,512)
  net.id=8
  await run()
  assert.equal(trace.cap,512) // RCP headroom for Wi-Fi. Admission follows the live route.
  assert.ok(trace.max<=64)
  assert.equal(item.phase,Phase.Done)
  assert.equal(trace.bytes,trace.total)
})

test('failed probes record only finite reasons, never mix unconfirmed representations or retry a denial', async () => {
  for (const [mode,reason,retain] of [['weak','no-validator',false],['unconfirmed-date','no-validator',false],
    ['duplicate','invalid',false],['ignored','range-ignored',false],['changed','version-changed',true],['limited','limited',true],['denied','denied',true]]) {
    const {prepare,Phase,trace}=simulate(mode)
    const {item,run,record}=await prepare()
    await run()
    assert.equal(item.phase,mode==='changed'?Phase.Lost:retain?Phase.Failed:Phase.Ready,mode)
    assert.equal(item.rangeReason,reason,mode)
    assert.equal(item.activeLanes,0)
    if(mode!=='changed') assert.equal(trace.starts.length,1)
    if(!retain) assert.equal(item.transport,'system')
    assert.doesNotMatch(record(),/credentials|private|file\.test|version"/)
  }
})

test('a route downgrade limits later admissions while keeping already dispatched requests', async () => {
  const releases=[]
  let active=0, peak=0, starts=0
  const api={
    Request:class {},
    createSession:()=>({cancel(){},close(){},
      async fetch(req) {
        starts++
        peak=Math.max(peak,++active)
        await new Promise(resolve=>releases.push(resolve))
        active--
        req.destination(new Uint8Array([7]).buffer)
        return {statusCode:206,headers:{}}
      }
    })
  }
  const {RangePool,net,timers}=fixture({},undefined,api)
  const pool=new RangePool(cdn,{},false,8,2)
  assert.ok(await pool.open())
  const requests=Array.from({length:24},(_,i)=>
    pool.get({first:i,last:i},'',()=>{},async()=>{}))
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(starts,8)
  net.id=8
  assert.equal(timers.size,1)
  timers.forEach(f=>f())
  assert.equal(pool.limit(),2)
  assert.equal(active,8)
  peak=0
  for (let i=0;i<10 && releases.length;i++) {
    releases.splice(0).forEach(f=>f())
    await new Promise(resolve=>setImmediate(resolve))
    assert.ok(active<=2)
  }
  await Promise.all(requests)
  await pool.close()
  assert.equal(timers.size,0)
  assert.equal(starts,24)
  assert.equal(peak,2)
})

test('Wi-Fi-only reservation mismatch never releases a saved checkpoint to a less restricted task', async () => {
  const file='id1_strict.bin', tid='strict'
  const record={file,tid,phase:'已暂停',platform:'uc',wifi:true,expectedSize:bytes,rangeLanes:8,received:8192}
  const {Queue,Phase,agent,files}=fixture({}, {items:[record],options:{concurrency:1,driveConnections:8,connectionPolicy:4}})
  const temp='/app/transfers/'+file+'.part'
  files.set(temp,'verified')
  files.set(temp+'.ranges','checkpoint')
  agent.configs.set(tid,{action:0,url:cdn,network:0,headers:{}})
  await Queue.init(ctx)
  const item=Queue.all()[0]
  assert.equal(item.phase,Phase.Paused)
  assert.equal(item.rangeLanes,8)
  assert.equal(item.rangeReason,'reservation-mismatch')
  assert.equal(Queue.fast.has(tid),false)
  assert.equal(files.get(temp+'.ranges'),'checkpoint')
  assert.equal(files.get(temp),'verified')
  let started=0
  Queue.start=async()=>{started++}
  await Queue.resume(item)
  assert.equal(started,0)
  agent.configs.set(tid,{action:0,url:cdn,network:1,metered:false,headers:{}})
  await Queue.resume(item)
  assert.equal(started,1)
  assert.equal(Queue.fast.has(tid),true)
})

test('manual 8 from an older index remains selected even when the network is fast',async()=>{
  const {Queue,files,add}=fixture({}, {items:[],options:{driveConnections:8,concurrency:1,limit:0}})
  await Queue.init(ctx)
  assert.equal(Queue.options().driveConnections,8)
  assert.equal((await add('uc',Queue.options().driveConnections)).rangeLanes,8)
  assert.equal(JSON.parse(files.get('/app/transfers/queue.json')).options.driveConnections,8)
})

test('a completed system reservation is reconciled without asking for a now-retired request config', async () => {
  const file='task_done.bin',tid='done'
  const record={file,tid,phase:'已暂停',platform:'quark',wifi:false,expectedSize:bytes,rangeLanes:8,received:0}
  const {Queue,Phase,agent,files}=fixture({}, {items:[record],options:{concurrency:1}})
  files.set('/app/transfers/'+file,{length:bytes})
  agent.State.COMPLETED=4
  agent.show=async()=>({progress:{state:4,processed:bytes,sizes:[bytes]}})
  agent.getTask=async()=>{throw {code:21900006}}
  await Queue.init(ctx)
  assert.equal(Queue.all()[0].phase,Phase.Done)
  assert.equal(Queue.fast.has(tid),false)
})

test('per-drive limits isolate Quark from UC, persist overrides, and distinguish automatic from inherited',async()=>{
  const {Queue,files}=fixture()
  await Queue.init(ctx)
  Queue.configure(2,false,0,true,8)
  Queue.setConnections('quark',128)
  Queue.setConnections('uc',0)
  const before=Queue.options()
  assert.equal(before.driveConnections,8)
  assert.equal(Queue.connectionSetting('quark'),128)
  assert.equal(Queue.connectionSetting('uc'),0)
  assert.equal(Queue.connectionSetting('baidu'),-1)
  const persisted=JSON.parse(files.get('/app/transfers/queue.json'))
  const {Queue:restored}=fixture({},persisted)
  await restored.init(ctx)
  for(const [platform,cap,mode] of [['quark',128,'manual'],['uc',512,'auto'],['baidu',8,'manual']]){
    await restored.add(cdn,platform+'.bin',{},undefined,bytes,platform)
    const item=restored.all().find(r=>r.platform===platform)
    assert.equal(item.rangeLanes,cap)
    assert.equal(item.rangeMode,mode)
  }
  restored.setConnections('quark',-1)
  assert.equal(restored.connectionSetting('quark'),-1)
  restored.setConnections('',4)
  assert.equal(restored.all().find(r=>r.platform==='quark').rangeLanes,128)
  await restored.add(cdn+'-new','second.bin',{},undefined,bytes,'quark')
  assert.equal(restored.all().find(r=>r.name==='second.bin').rangeLanes,4)
  assert.equal(restored.connectionSetting('uc'),0)
})

test('overrides cannot elevate a provider above its limit or revive an invalid stored key',async()=>{
  for(const value of [null,'broken',[],{baidu:512,quark:13,uc:'8',lanzou:4,unknown:8,constructor:16}]){
    const {Queue,files}=fixture({}, {items:[],options:{concurrency:2,driveConnections:0,connectionPolicy:5,byDrive:value}})
    await Queue.init(ctx)
    assert.deepEqual(Queue.options().byDrive,{})
    Queue.setConnections('pan123',32)
    Queue.setConnections('pan123',128)
    Queue.setConnections('unknown',4)
    Queue.setConnections('__proto__',8)
    assert.deepEqual(JSON.parse(files.get('/app/transfers/queue.json')).options.byDrive,{pan123:32})
    Queue.setConnections('pan123',1)
    await Queue.add(cdn,'single.bin',{},undefined,bytes,'pan123')
    assert.equal(Queue.all()[0].rangeReason,'manual-single')
  }
})

test('a costlier route can recover and drain pending ranges again without waiting for a slow response',async()=>{
  const pending=[]
  const api={
    Request:class {},
    createSession:()=>({cancel(){},close(){},async fetch(req){
      await new Promise(resolve=>pending.push(resolve))
      req.destination(new Uint8Array([2]).buffer)
      return {statusCode:206,headers:{}}
    }})
  }
  const {RangePool,net,timers}=fixture({},undefined,api)
  const pool=new RangePool(cdn,{},false,8,2)
  const step=async()=>{timers.forEach(f=>f());await new Promise(resolve=>setImmediate(resolve))}
  await pool.open()
  net.id=8
  await step()
  assert.equal(pool.limit(),2)
  const jobs=Array.from({length:8},(_,i)=>pool.get({first:i,last:i},'',()=>{},async()=>{}))
  await step()
  assert.equal(pending.length,2)
  net.id=9
  await step()
  assert.equal(pending.length,4)
  await step()
  assert.equal(pool.limit(),8)
  assert.equal(pending.length,8)
  pending.forEach(done=>done())
  await Promise.all(jobs)
  await pool.close()
  assert.equal(timers.size,0)
})

test('a paused automatic task can use a better route without changing its checkpoint block size',async()=>{
  for (const [stored,mode,cap] of [[64,'auto',256],[512,'auto',512],[8,'',8],[64,'manual',64]]){
    const {DriveRanges,Download,files,net}=fixture({id:8})
    const item=Object.assign(new Download(),{rangeMode:mode,platform:'quark',rangeLanes:stored,received:1048576,expectedSize:bytes})
    files.set('/x.part','part')
    files.set('/x.part.ranges','map')
    const job=new DriveRanges(ctx,{url:cdn},item,stored)
    const before=job.streamingBlock()
    net.id=9
    assert.equal(job.routeLimit('/x.part'),cap)
    assert.equal(job.streamingBlock(),before)
    assert.equal(item.rangeLanes,stored)
    assert.equal(files.get('/x.part.ranges'),'map')
  }
})

test('when lanes are occupied a seek promotes only a queued request from the same file', async () => {
  const order = [], pending = []
  const api = {
    Request: class { constructor(url,method,headers){ this.range = headers.Range } },
    createSession: () => ({cancel(){},close(){},
      async fetch(req) {
        order.push(req.range)
        await new Promise(resolve => pending.push(resolve))
        req.destination(new Uint8Array([7]).buffer)
        return {statusCode:206,headers:{}}
      }
    })
  }
  const {RangePool} = fixture({}, undefined, api)
  const pool = new RangePool(cdn, {}, false, 1)
  assert.ok(await pool.open())
  const tasks = Array.from({length:5}, (_, i) => pool.get({first:i,last:i}, '', () => {}, async () => {}))
  const flush = () => new Promise(resolve => setImmediate(resolve))
  await flush()
  assert.deepEqual(order, ['bytes=0-0'])
  pool.needed = () => [4]
  pending.shift()()
  await flush()
  assert.deepEqual(order, ['bytes=0-0','bytes=4-4'])
  pool.needed = () => []
  while (pending.length) {
    assert.equal(pending.length, 1)
    pending.shift()()
    await flush()
  }
  await Promise.all(tasks)
  assert.deepEqual(order.slice().sort(),Array.from({length:5}, (_, i) => 'bytes='+i+'-'+i))
  await pool.close()
})
