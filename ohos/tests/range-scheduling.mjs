// Offline network fixtures. All file contents and platform requests stay in memory.
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import { createHash } from 'node:crypto'

const source = ['TransferModel.ts', 'Parallel.ets', 'WifiAccess.ets', 'DownloadSource.ets', 'RangePool.ets', 'RangeCheckpoint.ts', 'DriveRanges.ets', 'Queue.ets']
  .map(name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const factory = new Function('AccountStore', 'request', 'fs', 'util', 'rcp', 'connection',
  'deviceInfo', 'setInterval', 'clearInterval', 'setTimeout', 'clearTimeout', 'Date', 'hash',
  stripTypeScriptTypes(source, {mode:'transform'}) +
    '\nreturn { Queue, Phase, Download, WifiAccess, RangePool, RangeRetries, DriveRanges, DownloadSource, lanesFor, sample, displaySize }')

const bytes = 315 * 1024 * 1024, ctx = {filesDir:'/app', cacheDir:'/cache'}
const cdn = 'https://file.test/file?auth=private'
function fixture(network = {}, persisted, rcp = {}, clock = Date) {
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
    f=>{timers.add(f);return f}, f=>timers.delete(f), f=>{setImmediate(f);return 1}, ()=>{}, clock, {
      createHash(name){const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}
    })
  const {Queue,Phase} = read
  Queue.schedule=()=>{}
  Queue.start=async item=>{item.phase=Phase.Paused}
  async function add(platform, config=0, wifi=false, size=bytes, url=cdn, limit=0) {
    Queue.configure(1,wifi,limit,true,config)
    await Queue.add(url,'x.bin',{},undefined,size,platform)
    return Queue.all()[0]
  }
  return {...read,net,files,fs,agent,add,timers,connection}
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
    guangya:64,pan115:16,ilanzou:64,xunlei:8,pikpak:8,feijipan:8,aliyun:8,baidu:8,ctfile:8})) {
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
          if(first && trace.reply) return trace.reply(req,first,last)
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
  fs.stat=async()=>({size:Math.max(size,trace.partial??0),ino:mode==='replaced-on-open'?14n:12n,mtimeNs:1n,ctimeNs:2n,isFile:()=>true})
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

const fetchOne = (pool, first=0) => pool.get({first,last:first}, '', () => {}, async () => {})

test('strict Wi-Fi checks binding on admission, coalesces a burst and refuses queued work before the timer', async()=>{
  for (const loss of ['binding','route']) {
    let calls=0, checks=0, unlock
    const api={Request:class {}, createSession:()=>({cancel(){},close(){},async fetch(req){
      calls++
      if(calls===513) await new Promise(resolve=>{unlock=resolve})
      req.destination(Uint8Array.of(1).buffer)
      return {statusCode:206,headers:{}}
    }})}
    const {RangePool,net,timers,connection}=fixture({bound:9},undefined,api)
    const pool=new RangePool(cdn,{},true,512)
    assert.ok(await pool.open())
    connection.getAppNetSync=()=>{checks++;return {netId:net.bound}}
    await Promise.all(Array.from({length:512},(_,i)=>fetchOne(pool,i)))
    assert.ok(checks > 0 && checks < 5)
    const single=new RangePool(cdn,{},true,1)
    assert.ok(await single.open())
    const running=fetchOne(single)
    const held=assert.rejects(fetchOne(single,1),/offline|cancelled/)
    await new Promise(resolve=>setImmediate(resolve))
    if(loss==='binding') net.bound=0
    else net.id=8
    unlock()
    await Promise.all([running,held])
    await assert.rejects(fetchOne(pool),/offline|cancelled/)
    assert.equal(calls,513)
    assert.equal(single.disconnected,true)
    assert.equal(pool.disconnected,true)
    await Promise.all([single.close(),pool.close()])
    assert.equal(timers.size,0)
  }
})

test('Retry-After throttles only the issuing host, including queued slots, until its exact deadline', async()=>{
  for (const code of [429,503]) {
    class Clock extends Date { static now() { return now } }
    let now=Date.UTC(2026,1,1), calls=0
    const api={Request:class {}, createSession:()=>({cancel(){},close(){},async fetch(req){
      if (++calls===1) {
        const headers={'rEtRy-AfTeR':[code===503?'60':new Date(now+60000).toUTCString()]}
        if(code===429){
          const events=req.configuration.tracing.httpEventsHandler
          events.onStatusCodeReceive(code)
          events.onHeaderReceive?.(headers)
          req.destination(new ArrayBuffer(4096))
          throw Error('cancelled oversized error page')
        }
        return {statusCode:code,headers}
      }
      req.destination(Uint8Array.of(1).buffer)
      return {statusCode:206,headers:{}}
    }})}
    const {RangePool}=fixture({},undefined,api,Clock)
    const first=new RangePool(cdn,{},false,1)
    const same=new RangePool('https://FILE.TEST:443/b?other',{},false,1)
    const other=new RangePool('https://another.test/a',{},false,1)
    for(const pool of [first,same,other])assert.ok(await pool.open())
    await Promise.all([assert.rejects(fetchOne(first),/limited/),assert.rejects(fetchOne(first,1),/limited|cancelled/)])
    await first.close()
    await fetchOne(other)
    now+=59999
    await assert.rejects(fetchOne(same),/limited/)
    assert.equal(calls,2)
    now++
    await fetchOne(same)
    assert.equal(calls,3)
    await Promise.all([same.close(),other.close()])
  }
})

test('Retry-After is effective before the error body finishes, in either event order', async()=>{
  for (const headerFirst of [false,true]) {
    let now=Date.UTC(2026,1,1), calls=0, unlock
    class Clock extends Date { static now() { return now } }
    const api={Request:class {},createSession:()=>({cancel(){},close(){},async fetch(req){
      if(++calls>1) {
        req.destination(Uint8Array.of(1).buffer)
        return {statusCode:206,headers:{}}
      }
      const {onStatusCodeReceive,onHeaderReceive}=req.configuration.tracing.httpEventsHandler
      const headers={'Retry-After':'60'}
      if(headerFirst) onHeaderReceive(headers)
      onStatusCodeReceive(503)
      if(!headerFirst) onHeaderReceive(headers)
      await new Promise(resolve=>{unlock=resolve})
      return {statusCode:503,headers}
    }})}
    const {RangePool}=fixture({},undefined,api,Clock)
    const first=new RangePool(cdn,{},false,1), next=new RangePool(cdn,{},false,1)
    assert.ok(await first.open())
    assert.ok(await next.open())
    const running=assert.rejects(fetchOne(first),/limited/)
    await new Promise(resolve=>setImmediate(resolve))
    await assert.rejects(fetchOne(next),/limited/)
    now+=20000
    unlock()
    await running
    now+=40000
    await fetchOne(next)
    assert.equal(calls,2)
    await Promise.all([first.close(),next.close()])
  }
})

test('Retry-After rejects malformed authorities and dates, bounds hosts and discards expired entries',()=>{
  let now=Date.UTC(2026,1,1)
  class Clock extends Date { static now() { return now } }
  const {RangePool}=fixture({},undefined,{},Clock)
  for(const name of ['user@file.test','user:pass@file.test','file.test:65536','file.test\\other','bad..test']){
    assert.equal(RangePool.defer('https://'+name+'/a','60'),false)
  }
  for(const value of ['0','-1','3.5','60 seconds','Sun, 31 Feb 2030 00:00:00 GMT',new Date(now-1000).toUTCString()]){
    assert.equal(RangePool.defer(cdn,value),false)
  }
  assert.equal(RangePool.deadlines.size,0)
  assert.ok(RangePool.defer(cdn,'60'))
  assert.ok(RangePool.defer(cdn,'2'))
  for(let i=0;i<300;i++) assert.ok(RangePool.defer('https://f'+i+'.test/data','5'))
  assert.ok(RangePool.deadlines.size<=256)
  now+=5000
  assert.ok(RangePool.defer('https://another.test/data','1'))
  assert.deepEqual([...RangePool.deadlines.keys()],['file.test','another.test'])
})

test('a 503 with Retry-After preserves verified slots, stops retries and cannot fall back on resume', async()=>{
  let calls=0
  const api={Request:class {},createSession:()=>({close(){},cancel(){},async fetch(){
    calls++
    return {statusCode:503,headers:{'Retry-After':'45'}}
  }})}
  const {Queue,Phase,files,fs,add,DriveRanges}=fixture({},undefined,api)
  await Queue.init(ctx)
  const row=await add('guangya',16,false,16*1024*1024)
  const job=Queue.fast.get(row.tid)
  const part=Queue.path(row)+'.part'
  files.set(part,'x'.repeat(8192))
  fs.open=async p=>({fd:p})
  fs.stat=async fd=>fs.statSync(fd)
  fs.close=async()=>{}
  fs.fsync=async()=>{}
  fs.rename=async(a,b)=>fs.renameSync(a,b)
  Object.assign(job,{done:8192,validator:'"original"'})
  job.complete.add(-1)
  await Queue.runParallel(row,job)
  assert.equal(row.rangeReason,'limited')
  assert.equal(row.phase,Phase.Failed)
  assert.equal(row.retries,0)
  const checkpoint=files.get(part+'.ranges')
  assert.deepEqual(JSON.parse(checkpoint).pieces,[-1])
  const starts=calls
  await Queue.runParallel(row,job)
  assert.equal(calls,starts)
  assert.equal(row.phase,Phase.Failed)
  assert.equal(row.rangeReason,'limited')
  assert.equal(files.get(part+'.ranges'),checkpoint)
  assert.equal(Queue.fast.get(row.tid),job)
  const restored=new DriveRanges(ctx,{url:cdn},row,16)
  assert.equal(row.received,8192)
  await Queue.runParallel(row,restored)
  assert.equal(row.received,8192)
  assert.equal(row.rangeReason,'limited')
  assert.equal(files.get(part+'.ranges'),checkpoint)
  assert.equal(calls,starts)
})

test('system range refusals with Retry-After also stop a new pool for the same host', async()=>{
  let requests=0
  const {DriveRanges,Download,RangePool}=fixture({},undefined,{
    Request:class {},createSession:()=>({close(){},cancel(){},async fetch(){requests++;throw Error('unexpected')}})
  })
  const job=new DriveRanges(ctx,{url:cdn},new Download(),8)
  const task={tid:'piece',on(name,handler){this[name]=handler},async start(){
    this.response({statusCode:503,headers:new Map([['Retry-After',['60']]])})
  }}
  await assert.rejects(job.transfer(task,{first:0,last:8191}),/limited/)
  const pool=new RangePool(cdn,{},false,16)
  assert.ok(await pool.open())
  await assert.rejects(fetchOne(pool),/limited/)
  assert.equal(requests,0)
  await pool.close()
})

test('five-second rate follows actual range progress even when 1100ms UI ticks miss every burst',async()=>{
  let now=1000000, received=8192
  class Clock extends Date { static now(){return now} }
  const {Queue,Phase,files,add,displaySize}=fixture({},undefined,{},Clock)
  await Queue.init(ctx)
  const row=await add('quark')
  const job=Queue.fast.get(row.tid)
  row.phase=Phase.Running
  row.total=row.expectedSize
  const flush=(bytes,delay)=>{
    now+=delay
    received+=bytes
    job.done=8192+Math.floor((received-8192)/131072)*131072
    job.progress.set('live',received-job.done)
    job.update()
    assert.equal(row.received,received)
  }
  flush(0,0)
  const ui=[]
  for(let i=0;i<10;i++){
    flush(39*131072,550)
    if(!i)assert.ok(row.rate>0)
    flush(169*1024,550)
    ui.push(displaySize(row.rate))
  }
  assert.equal(row.received-8192,52848640)
  assert.deepEqual(ui.slice(0,4),Array(4).fill('4.6 MB'))
  // At the end of each cycle the last 5 s cover four full cycles,
  // one slow half-cycle and the final 50 ms of the preceding burst.
  const expected=(4*(39*131072+169*1024)+169*1024+39*131072*50/550)/5
  assert.ok(Math.abs(row.rate-expected)<1)
  assert.deepEqual(ui.slice(4),Array(6).fill('4.2 MB'))
  Queue.save()
  const saved=JSON.parse(files.get('/app/transfers/queue.json')).items[0]
  assert.equal(saved.received,row.received)
  for (const key of ['rate','sampleTime','sampleBytes','samples']) assert.ok(!(key in saved))
})

test('speed resets on idle, pause, progress rollback and long suspension without mixing active jobs',async()=>{
  let now=10000
  class Clock extends Date { static now(){return now} }
  const {Queue,Download,Phase,sample}=fixture({},undefined,{},Clock)
  const make=()=>Object.assign(new Download(),{phase:Phase.Running,rangeLanes:512})
  const a=make(), b=make()
  for(let n=0;n<=5;n++,now+=500){
    sample(a,100+n*300,now)
    sample(b,110+n*400,now)
  }
  assert.equal(a.rate+b.rate,1400)
  sample(a,1700,now-300)
  sample(a,1650,now-200)
  assert.equal(a.rate,0)
  assert.equal(b.rate,800)
  sample(a,2050,now+300)
  assert.equal(a.rate,800)
  a.phase=Phase.Paused
  await Queue.refresh(a)
  assert.equal(a.rate,0)
  a.phase=Phase.Running
  sample(a,2050,now+600)
  sample(a,3050,now+1100)
  assert.equal(a.rate,2000)
  for(const offset of [500,1000,1500,2000])sample(a,3050,now+1100+offset)
  assert.equal(a.rate,0)
  sample(a,3550,now+3600)
  assert.equal(a.rate,200)
  sample(a,5000,now+13600)
  assert.equal(a.rate,0)
  sample(a,5200,now+14100)
  assert.equal(a.rate,400)
  // System downloads keep reporting the same counter while stalled.
  // These polls cannot become a new baseline for the first byte after sleep.
  for(let poll=1;poll<=9;poll++)sample(a,5200,now+14100+1000*poll)
  sample(a,9500,now+24100)
  assert.equal(a.rate,0)
  sample(a,9900,now+25100)
  assert.equal(a.rate,400)
})

test('pause and queue restore discard live samples, including pre-upgrade counters',async()=>{
  const first=fixture()
  await first.Queue.init(ctx)
  const row=await first.add('quark')
  row.phase=first.Phase.Running
  first.sample(row,100,10000)
  first.sample(row,5100,11000)
  assert.equal(row.rate,5000)
  await first.Queue.pause(row)
  assert.equal(row.phase,first.Phase.Paused)
  assert.equal(row.rate,0)
  const persisted=JSON.parse(first.files.get('/app/transfers/queue.json'))
  assert.equal(persisted.items[0].received,5100)
  Object.assign(persisted.items[0],{sampleTime:11000,sampleBytes:5100,rate:5000})
  const restored=fixture({},persisted)
  await restored.Queue.init(ctx)
  const resumed=restored.Queue.all()[0]
  assert.equal(resumed.rate,0)
  resumed.phase=restored.Phase.Running
  restored.sample(resumed,5100,11200)
  restored.sample(resumed,5600,11700)
  assert.equal(resumed.rate,1000)
  restored.Queue.save()
  assert.doesNotMatch(restored.files.get('/app/transfers/queue.json'),/"(rate|sampleTime|sampleBytes)":/)
})

test('after a cold renewal the range reader requests exactly the missing bytes, or starts over on a new URL',async()=>{
  for(const mode of ['same','different','changed','truncated','replaced-on-open','rewritten']){
    const {prepare,Phase,trace,DownloadSource,DriveRanges,Queue,files,fs}=simulate(mode)
    const stat=fs.statSync
    let mtimeNs=1n
    fs.statSync=p=>({...stat(p),ino:12n,mtimeNs,ctimeNs:2n,isFile:()=>true})
    const {item,job}=await prepare()
    item.original='verified'
    item.sourceExpired=true
    item.total=trace.total
    const temp=Queue.path(item)+'.part'
    const source=new DownloadSource(cdn,{},trace.total,async()=>{
      if(mode==='rewritten')mtimeNs++
      if(mode==='truncated'){
        files.set(temp,{length:8192})
        trace.partial=8192
      }
      return {url:mode==='different'?cdn+'&renewed=1':cdn,headers:{Referer:'https://disk.test'},bytes:trace.total}
    },()=>true)
    job.source=source
    job.checkpoint=temp+'.ranges'
    job.validator='"version"'
    job.complete.add(-1)
    job.complete.add(0)
    job.complete.add(2)
    job.done=job.probe+job.block*2
    files.set(temp,{length:job.probe+job.block*3})
    trace.partial=files.get(temp).length
    await job.save(temp,true)
    const saved=files.get(job.checkpoint)
    assert.ok(saved,mode)
    assert.doesNotMatch(saved,/test|auth|private|https|Referer/)
    const reader=new DriveRanges(ctx,job.config,item,item.rangeLanes,source)
    assert.equal(reader.reopenExpired(temp),true,mode)
    Queue.sources.set(item.tid,source)
    await Queue.runParallel(item,reader)
    if(['truncated','replaced-on-open','rewritten'].includes(mode)){
      assert.equal(item.phase,Phase.Lost,mode)
      assert.equal(files.get(job.checkpoint),saved,mode)
      assert.equal(trace.starts.length,0)
    }else if(mode==='changed'){
      assert.equal(item.phase,Phase.Lost,mode)
      assert.equal(item.rangeReason,'version-changed')
    }else{
      assert.equal(item.phase,Phase.Done,mode)
      assert.equal(trace.bytes,trace.total-(mode==='same'?job.done:0),mode)
      assert.equal(item.received,trace.total,mode)
      assert.equal(trace.starts.includes(0),mode==='different')
      assert.equal(trace.starts.includes(job.probe),mode==='different')
      assert.equal(trace.starts.includes(job.probe+2*job.block),mode==='different')
      assert.equal(trace.starts.includes(job.probe+job.block),true)
      assert.equal(new Set(trace.starts).size,trace.starts.length)
    }
  }
})

// Exercise the actual reservation loop with interval metadata only. One logical
// block remains the unit of resumption even if a request covers more than one.
function fastFixture(lanes=64,transport={}) {
  let now=0
  const model=fixture({},undefined,transport, { now:()=>now })
  const total=330543057
  const item=Object.assign(new model.Download(),{total,expectedSize:total,rangeMode:'auto',platform:'quark',
    fast:true,rangeLanes:lanes,retryLimit:3})
  const job=new model.DriveRanges(ctx,{url:cdn},item,lanes)
  job.pool={limit:()=>lanes}
  job.chooseBlock()
  job.validator='"same"'
  job.complete.add(-1)
  job.done=job.probe
  job.save=async()=>{}
  return {...model,item,job,total,advance:ms=>{now+=ms}}
}

test('healthy fast transfers use fewer requests without changing coverage or extending a slow or playback lane',async()=>{
  for(const mode of ['healthy','slow','ordinary','playing','many','restored','retry','agent']){
    const lanes=mode==='many'?256:64
    const {item,job,total,advance}=fastFixture(lanes)
    if(mode==='ordinary')item.fast=false
    if(mode==='playing')job.playing={priority:()=>undefined}
    if(mode==='restored')job.block=128*1024
    if(mode==='agent'){job.pool=undefined;job.systemLanes=64}
    const {probe,block}=job, count=Math.ceil((total-probe)/block)
    const done=new Set(),calls=[]
    let seen=probe,inFlight=0,peak=0
    if(mode==='restored') for(const index of [0,7,8,99,251,252,503,940,1250,2200]){
      job.complete.add(index);done.add(index);seen+=block
    }
    job.fetch=async(fd,index,{first,last})=>{
      const length=last-first+1
      assert.equal(first,probe+index*block)
      assert.ok(length>0&&length<=1024*1024&&last<total)
      assert.ok(last+1===total || length%block===0)
      calls.push(length)
      for(let i=index;probe+i*block<=last;i++){
        assert.equal(done.has(i),false)
        done.add(i)
      }
      seen+=length
      peak=Math.max(peak,inFlight+=length)
      await Promise.resolve()
      if(mode==='retry')item.retries++
      advance(mode==='slow'?25000:2)
      inFlight-=length
    }
    await Promise.all(Array.from({length:lanes},()=>job.worker(1)))
    assert.equal(job.failed,false)
    assert.equal(seen,total)
    assert.equal(done.size,count)
    assert.ok(peak<=64*1024*1024)
    assert.equal(calls.at(-1),(total-probe)%block)
    if(mode==='agent') assert.ok(calls.length<500)
    else if(mode==='healthy'||mode==='restored'){
      assert.ok(calls.length<count*0.6,mode+': '+calls.length)
      assert.ok(calls.slice(0,lanes).every(n=>n===block))
      assert.equal(Math.max(...calls),1024*1024)
    } else assert.equal(calls.length,count)
  }
})

test('coalescing adapts to the last completed interval, contracts near the tail and stays off during a seek',()=>{
  const {job}=fastFixture()
  const b=job.block
  assert.equal(job.streamSpan(1000*b,0,0),b)
  assert.equal(job.streamSpan(1000*b,b,21000),b)
  assert.equal(job.streamSpan(1000*b,b,4000),2*b)
  assert.equal(job.streamSpan(1000*b,2*b,7000),4*b)
  assert.equal(job.streamSpan(1000*b,4*b,39000),b)
  assert.equal(job.streamSpan(63*b,4*b,3000),b)
  job.playing={priority:()=>undefined}
  assert.equal(job.streamSpan(1000*b,4*b,1),b)
})

test('one verified positional write commits all covered slots, never the slots of a short write or wrong entity',async()=>{
  for(const mode of ['ok','short','wrong','tail']){
    const {fs,job,total}=fastFixture()
    const {probe,block}=job
    const index=mode==='tail'?Math.floor((total-probe)/block)-1:4
    const piece={first:probe+index*block,last:Math.min(total,probe+(index+4)*block)-1}
    const size=piece.last-piece.first+1
    const writes=[]
    fs.write=async(fd,data,{offset})=>{writes.push([offset,data.byteLength]);return size-(mode==='short'?1:0)}
    const pool={get:async(p,tag,progress,consume)=>consume({range:'bytes '+p.first+'-'+p.last+'/'+total,
      status:206,tag:mode==='wrong'?'"changed"':tag,bytes:{byteLength:size}})}
    const work=job.pooled(1,index,piece,pool)
    const ok=mode==='ok'||mode==='tail'
    if(ok)await work
    else await assert.rejects(work,mode==='short'?/storage/:/invalid/)
    assert.equal(job.done,probe+(ok?size:0))
    assert.deepEqual(writes,mode==='wrong'?[]:[[piece.first,size]])
    for(let i=-1;i<5;i++) assert.equal(job.complete.has(index+i),ok&&i>=0&&i*block<size)
  }
})

test('a transient merged read retries by block and skips already verified subranges without retrying refusals',async()=>{
  for(const mode of ['transient','version-changed','denied','limited','storage','invalid','cancelled']){
    const {job,item,RangeRetries}=fastFixture()
    const {block,probe}=job
    job.retry=new RangeRetries(item,()=>job.done)
    const seen=[],writes=[]
    let failOnce=true
    job.pooled=async(fd,index,piece)=>{
      const size=piece.last-piece.first+1
      assert.equal(piece.first,probe+index*block)
      seen.push([index,size])
      if(size>block)throw Error(mode)
      if(index===2&&failOnce){failOnce=false;throw Error('transient')}
      assert.equal(job.complete.has(index),false)
      writes.push(index)
      job.committed(index,size)
    }
    const work=job.fetch(1,0,{first:probe,last:probe+4*block-1})
    if(mode==='transient'){
      await work
      assert.deepEqual(seen,[[0,4*block],[0,block],[1,block],[2,block],[2,block],[3,block]])
      assert.deepEqual(writes,[0,1,2,3])
      assert.equal(item.retries,2)
      assert.equal(job.done,probe+4*block)
    } else {
      await assert.rejects(work,new RegExp(mode))
      assert.deepEqual(seen,[[0,4*block]])
      assert.deepEqual(writes,[])
      assert.equal(item.retries,0)
    }
  }
})

test('a transient wave waits for one verified recovery before sharing up to four existing retry lanes',async()=>{
  for (const [mode,limit] of [['down',64],['busy',64],['cancel',64],['no-progress',64],['healthy',16],['healthy',32],['healthy',64]]){
    const {RangeRetries,Download}=fixture()
    const item=Object.assign(new Download(),{retryLimit:5})
    let verified=0, active=0, peak=0, first=0
    const retry=new RangeRetries(item,()=>verified)
    const starts=[]
    const claims=Array.from({length:64},(_,index)=>{
      let tries=0
      return retry.request(index,async()=>{
        if(tries++===0)throw Error('transient')
        if(!verified)first++
        starts.push(index)
        peak=Math.max(peak,++active)
        await new Promise(done=>setImmediate(done))
        active--
        if(mode==='down')throw Error('transient')
        if(mode==='busy')throw Error('limited')
        if(mode==='cancel')retry.cancel()
        if(mode!=='no-progress')verified++
        return index
      },limit)
    })
    const settled=await Promise.allSettled(claims)
    if(['down','busy','cancel'].includes(mode)){
      assert.equal(peak,1)
      assert.equal(item.retries,mode==='down'?2:1)
      assert.equal(starts.length,item.retries)
      assert.ok(settled.slice(1).every(result=>result.status==='rejected'))
    } else {
      assert.deepEqual(settled.map(x=>x.value),Array.from({length:64},(_,i)=>i))
      assert.equal(item.retries,64)
      assert.equal(first,mode==='no-progress'?64:1)
      assert.equal(peak,mode==='no-progress'?1:limit/16)
    }
  }
})

test('a short or interrupted merged 206 only splits if its response still describes the original bytes',async()=>{
  for(const abort of [true,false]) for(const [field,value,reason] of [
    ['ETag','"new"','version-changed'],['Content-Range','bytes 8192-1056767/330543058','version-changed'],
    ['Content-Range','bytes 8193-1056768/330543057','invalid'],['Content-Encoding','gzip','invalid'],
    ['Content-Length','1','invalid'],['ETag','"same"',null]
  ]){
    const ranges=[],writes=[]
    const api={Request:class { constructor(url,method,headers){ this.range=headers.Range } },
      createSession:()=>({cancel(){},close(){},async fetch(req){
        const events=req.configuration.tracing.httpEventsHandler
        const [first,last]=req.range.slice(6).split('-').map(Number)
        const headers={ETag:'"same"','Content-Range':'bytes '+first+'-'+last+'/'+total}
        ranges.push(req.range)
        if(ranges.length===1)headers[field]=value
        events.onStatusCodeReceive(206)
        events.onHeaderReceive(headers)
        req.destination(new ArrayBuffer(ranges.length===1?2:last-first+1))
        if(abort&&ranges.length===1)throw Error('interrupted')
        return {statusCode:206,headers}
      }})}
    const {job,item,total,fs,RangePool,RangeRetries}=fastFixture(64,api)
    fs.write=async(fd,buffer,{offset})=>{writes.push(offset);return buffer.byteLength}
    const pool=job.pool=new RangePool(cdn,{},false,64)
    pool.observation={version:tag=>tag,probe(){},payload(){},timing(){}}
    job.retry=new RangeRetries(item,()=>job.done)
    assert.ok(await pool.open())
    try {
      const {probe,block}=job
      const work=job.fetch(1,0,{first:probe,last:probe+4*block-1})
      if(reason){
        await assert.rejects(work,new RegExp(reason),field)
        assert.deepEqual(ranges,['bytes=8192-1056767'])
        assert.deepEqual(writes,[])
        assert.equal(item.retries,0)
      }else{
        await work
        assert.equal(item.retries,1)
        assert.equal(ranges.length,5)
        assert.deepEqual(writes,[0,1,2,3].map(i=>probe+i*block))
      }
    } finally { await pool.close() }
  }
})

test('a slow throttling response takes precedence over an overlapping 403 before any URL renewal',async()=>{
  for(const code of [429,503]){
    const {trace,prepare,Queue,DownloadSource,RangePool,files}=simulate()
    const {item,job}=await prepare()
    let renewals=0,seen=0
    job.source=new DownloadSource(cdn,{},trace.total,async()=>{
      renewals++
      throw Error('unexpected renewal')
    },()=>true)
    trace.reply=async(req)=>{
      if(++seen===1){
        const events=req.configuration.tracing.httpEventsHandler
        const headers={'Retry-After':'120'}
        events.onStatusCodeReceive(code)
        events.onHeaderReceive(headers)
        await new Promise(resolve=>setImmediate(resolve))
        return {statusCode:code,headers}
      }
      return {statusCode:403,headers:{}}
    }
    const part=Queue.path(item)+'.part'
    assert.equal(await job.start(part),false)
    assert.ok(seen>=2)
    assert.equal(RangePool.cooling(cdn),true)
    assert.equal(renewals,0)
    assert.equal(item.rangeReason,'limited')
    assert.equal(item.sourceExpired,false)
    assert.ok(job.preserve())
    assert.deepEqual(JSON.parse(files.get(part+'.ranges')).pieces,[-1])
  }
})
