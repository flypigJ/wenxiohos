// Exercise a process boundary over an in-memory queue, including the actual
// binding, scheduler and renewal budget. The OS and provider are test doubles.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash,randomUUID} from 'node:crypto'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const src=name=>readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const code=['transfers/TransferModel.ts','transfers/DownloadSource.ets','transfers/RangeCheckpoint.ts',
  'transfers/DriveRanges.ets','transfers/Queue.ets','cloud/OriginalRecovery.ets']
  .map(src).join('\n')
const build=new Function('request','AccountStore','hash','util','fs','WifiAccess','TemporaryCopies',
  'originalStamp','validOriginalStamp','reopenOriginal','RangePool',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {Queue,Download,OriginalRecovery,Phase,DriveRanges}')
const bytes=184544
const unchanged='o1r'+('.'+'a'.repeat(64)).repeat(3)
const owner='local-owner'
const root='/app/transfers'
const tick=()=>new Promise(done=>setImmediate(done))
async function scenario({copy=false,original=true,range=false,expired=true,fast=false}={}){
  const bytes=fast ? 32*1024*1024 : 184544
  const s={active:owner,receipt:'c'.repeat(64),requests:0,configs:new Map(),started:[],removed:[],pin:0,partial:0,
    paused:[],watched:0,handles:0,observed:[],grants:[]}
  const data=new Map([[root,'']])
  const fs={OpenMode:{},accessSync:key=>data.has(key),openSync:fd=>({fd}),fsyncSync(){},closeSync(){},
    writeSync(fd,b){if(s.fail)throw Error('storage');data.set(fd,Buffer.from(b).toString());return b.byteLength},
    readTextSync:key=>data.get(key),statSync:key=>({size:data.get(key).length}),
    renameSync(a,b){data.set(b,data.get(a));data.delete(a)},unlinkSync:p=>{throw Error('must not erase a partial')}}
  const store={onRevoked(){},ownerId:()=>s.active,downloadId:()=>s.active,expired:()=>false,
    watching(){const before=s.active;return ()=>before===s.active},ownerAvailable:()=>true}
  const State={INITIALIZED:1,PAUSED:2,FAILED:3,COMPLETED:4,STOPPED:5,REMOVED:6,WAITING:7,RUNNING:8,RETRYING:9}
  s.states=State
  const agent={State,Mode:{BACKGROUND:0},Action:{DOWNLOAD:0},Network:{WIFI:1,ANY:2},
    async create(_,config){
      const tid=s.collision || 'job'+s.configs.size
      if(!s.configs.has(tid))s.configs.set(tid,config)
      return {tid}
    },
    async show(tid){return {tid:s.reportId??tid,action:0,saveas:s.reportPath,
      progress:{state:s.state,processed:s.partial,sizes:[bytes]}}},
    async getTask(_,tid){
      s.handles++
      await s.lookup?.()
      return {tid:s.other || tid,config:s.configs.get(tid),
        on(event,cb){assert.equal(event,'response');s.response=cb;s.watched++},
        off(event,cb){if(s.response===cb)s.response=undefined},
        async pause(){s.paused.push(tid)},async start(){s.started.push(tid)},async resume(){s.started.push(tid)}}
    },
    async remove(tid){s.removed.push(tid)}}
  const hash={createHash(name){const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}}
  const util={generateRandomUUID:()=>randomUUID(),TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}}
  const wifi={valid:()=>s.pin===1,unmetered:()=>false,async acquire(){if(s.offline)return false;s.pin++;return true},async release(){s.pin--}}
  function fresh(){return build({agent},store,hash,util,fs,wifi,{originalReceipt:()=>s.receipt},()=>unchanged,k=>k===unchanged,
    (platform,oid,stamp,size,temp)=>async (current,register,reuse)=>{
      assert.equal(platform,'quark');assert.equal(oid,owner);assert.equal(stamp,unchanged)
      assert.equal(temp,s.temp);assert.equal(size,bytes);assert.ok(current());assert.equal(s.pin,1)
      s.requests++
      s.grants.push(reuse)
      await s.during?.()
      return {url:'https://cdn.quark.cn/new',headers:{'X-Test':'fresh-header'},bytes:s.size??bytes}
    },{cooling:()=>false})}
  const ctx={filesDir:'/app'}
  const first=fresh(),q=first.Queue
  q.schedule=()=>{}
  await q.init(ctx,new first.OriginalRecovery())
  q.tick=async()=>{}
  q.options().wifi=true
  if(fast)q.options().byDrive={quark:1,quark_fast:8}
  s.temp=copy?randomUUID():''
  await q.add('https://cdn.quark.cn/old','sample.pdf',
    {'X-Test':'old-header'},undefined,bytes,'quark',owner,()=>true,async()=>{},fast,s.temp,'',
    original?{file:{id:'private-id',name:'sample.pdf',bytes,grant:'private-grant'},path:[{id:'private-dir'}]}:undefined)
  const item=q.all()[0]
  item.sourceExpired=expired
  if(range){item.rangeLanes=8;item.rangeMode='manual'}
  item.phase=first.Phase.Paused
  s.state=range||fast?State.INITIALIZED:State.FAILED
  q.save()
  const filename=root+'/queue.json'
  s.initial=JSON.parse(data.get(filename))
  s.restart=async()=>{
    data.set(filename,JSON.stringify(s.initial))
    const next=fresh()
    // Run the real range state machine; intercept only the actual transfer.
    next.DriveRanges.prototype.run=async function(){
      s.observed.push([this.lanes,this.source.url()])
      this.retained=true
      this.item.rangeReason=s.refuse?'denied':'limited'
      s.refuse=false
      return false
    }
    next.Queue.schedule=()=>{}
    await next.Queue.init(ctx,new next.OriginalRecovery())
    Object.assign(s,next,{item:next.Queue.all()[0]})
  }
  s.read=()=>data.get(filename)
  s.addCheckpoint=()=>data.set(root+'/'+s.initial.items[0].file+'.part.ranges','verified')
  return s
}

test('cold restart renews an empty expired original on explicit resume without replaying a save',async()=>{
  for(const copy of [false,true]){
    const s=await scenario({copy})
    assert.ok(s.initial.items[0].original)
    assert.doesNotMatch(s.read(),/https|private-id|private-grant|private-dir|old-header|fresh-header/)
    await s.restart()
    assert.equal(s.item.phase,s.Phase.Paused)
    assert.equal(s.requests,0)
    await s.Queue.resume(s.item)
    await tick()
    assert.equal(s.requests,1)
    assert.equal(s.pin,0)
    assert.equal(s.item.tid,'job1')
    assert.deepEqual(s.removed,['job0'])
    assert.equal(s.item.sourceExpired,false)
    assert.ok(new s.OriginalRecovery().valid(s.item))
    assert.equal(new s.OriginalRecovery().valid({...s.item,tid:'job0'}),false)
    assert.equal(new s.OriginalRecovery().valid({...s.item,file:s.initial.items[0].file}),false)
    assert.equal(s.configs.get('job1').metered,false)
    assert.equal(s.configs.get('job1').network,1)
    assert.doesNotMatch(s.read(),/https|old-header|fresh-header/)
  }
})

test('an anonymous, transcoded, unbound or replaced task cannot borrow the original resolver',async()=>{
  for(const kind of ['derivative','moved','size','account','temporary','malformed','duplicate']){
    const s=await scenario({copy:true,original:kind!=='derivative'})
    const saved=s.initial.items[0]
    if(kind==='moved') saved.file=randomUUID()+'_sample.pdf'
    if(kind==='size') saved.expectedSize++
    if(kind==='account') saved.owner='someone-else'
    if(kind==='temporary')saved.temporary=randomUUID()
    if(kind==='malformed')saved.original='https://invalid.test/do-not-persist'
    if(kind==='duplicate')s.initial.items.push({...saved,tid:'another'})
    await s.restart()
    await s.Queue.resume(s.item).catch(()=>{})
    await tick()
    assert.equal(s.requests,0,kind)
    assert.equal(s.configs.size,1,kind)
    assert.equal(s.started.length,0,kind)
    assert.equal(s.removed.length,0,kind)
    if(kind==='malformed')assert.ok(!s.item.original)
  }
})

test('recovery respects owner changes, queue failure, temporary receipt, partial and network policy',async()=>{
  for(const kind of ['wifi','owner','before','after','receipt','partial','checkpoint','size','storage']){
    const s=await scenario({copy:true})
    if(kind==='wifi')s.offline=true
    if(kind==='owner')s.active='other'
    if(kind==='before')s.receipt=''
    if(kind==='after')s.during=()=>{s.active='other'}
    if(kind==='receipt')s.during=()=>{s.receipt='d'.repeat(64)}
    if(kind==='partial')s.partial=8
    if(kind==='checkpoint')s.addCheckpoint()
    if(kind==='size')s.size=bytes+1
    if(kind==='storage')s.during=()=>{s.fail=true}
    await s.restart()
    await s.Queue.resume(s.item).catch(()=>{})
    await tick()
    assert.equal(s.item.tid,'job0',kind)
    assert.equal(s.item.sourceExpired,true,kind)
    assert.equal(s.started.length,0,kind)
    assert.ok(!s.removed.includes('job0'),kind)
    assert.equal(s.pin,0,kind)
    assert.equal(s.requests,['after','receipt','size','storage'].includes(kind)?1:0,kind)
    if(kind==='storage'){
      assert.equal(s.item.file,s.initial.items[0].file)
      assert.equal(s.item.original,s.initial.items[0].original)
      assert.ok(new s.OriginalRecovery().valid(s.item))
      assert.deepEqual(s.removed,['job1'])
    }
  }
})

test('a live range reservation recovers renewal on cold start but cannot reuse an expired partial',async()=>{
  const s=await scenario({copy:true,range:true,expired:false})
  await s.restart()
  const job=s.Queue.fast.get('job0')
  assert.ok(job.source)
  assert.equal(s.requests,0)
  await job.source.next(s.item,()=>true)
  assert.equal(s.requests,1)
  const partial=await scenario({range:true})
  partial.addCheckpoint()
  await partial.restart()
  await partial.Queue.resume(partial.item).catch(()=>{})
  await tick()
  assert.equal(partial.requests,0)
  assert.deepEqual(partial.started,[])
  assert.equal(partial.Queue.fast.size,0)
})

test('a damaged or aliased binding cannot resume, pause or remove another reservation', async()=>{
  for(const kind of ['malformed','wrong-tid','duplicate','duplicate-file','wifi']){
    const s=await scenario({expired:false})
    const saved=s.initial.items[0]
    saved.phase='下载中'
    s.state=s.states.RUNNING
    if(kind==='malformed')saved.original='invalid-marker'
    if(kind==='wrong-tid')saved.tid='job1'
    if(kind==='wifi')saved.wifi=false
    if(kind==='duplicate')s.initial.items.push({...saved,file:randomUUID()+'_x',original:undefined})
    if(kind==='duplicate-file')s.initial.items.push({...saved,tid:'job1',original:undefined})
    for(let i=0;i<2;i++){
      await s.restart()
      assert.doesNotMatch(s.read(),/invalid-marker/)
      const tasks=s.Queue.all().slice()
      for(const item of tasks){
        assert.equal(item.phase,s.Phase.Paused,kind)
        for(const op of ['pause','resume','remove'])await s.Queue[op](item).catch(()=>{})
      }
      assert.equal(s.Queue.all().length,tasks.length)
      assert.equal(s.Queue.fast.size,0)
      assert.equal(s.watched+s.requests+s.paused.length+s.removed.length+s.started.length,0,kind)
      s.Queue.save()
      assert.doesNotMatch(s.read(),/invalid-marker/)
      s.initial=JSON.parse(s.read())
    }
  }
})

test('marked ranges and whole requests require the matching OS handle, path and network policy', async()=>{
  for(const range of [true,false])for(const kind of ['tid','path','network','metered','action','roaming','unknown']){
    const s=await scenario({range,expired:false})
    const config=s.configs.get('job0')
    if(kind==='tid')s.other='job1'
    if(kind==='path')config.saveas+='-other'
    if(kind==='network')config.network=2
    if(kind==='metered')config.metered=true
    if(kind==='roaming')config.roaming=true
    if(kind==='unknown')delete config.roaming
    if(kind==='action')config.action=1
    await s.restart()
    await s.Queue.resume(s.item).catch(()=>{})
    assert.equal(s.Queue.fast.size,0,kind)
    assert.equal(s.item.phase,s.Phase.Paused,kind)
    await s.Queue.remove(s.item).catch(()=>{})
    assert.equal(s.Queue.all().length,1,kind)
    assert.equal(s.watched+s.requests+s.paused.length+s.removed.length+s.started.length,0,kind)
  }
})

test('a stale status cannot complete or replace a task before checking the OS reservation',async()=>{
  for(const range of [true,false])for(const state of ['COMPLETED','FAILED'])for(const key of ['reportId','reportPath']){
    const s=await scenario({range,expired:false})
    s[key]='other'
    s.state=s.states[state]
    await s.restart()
    await s.Queue.resume(s.item).catch(()=>{})
    assert.equal(s.item.phase,s.Phase.Paused)
    assert.equal(s.Queue.fast.size+s.started.length+s.requests+s.watched+s.removed.length,0)
    assert.ok(new s.OriginalRecovery().valid(s.item))
  }
})

test('a live system transfer regains a single response listener before the next refusal',async()=>{
  for(const state of ['RUNNING','WAITING','RETRYING']){
    const s=await scenario({expired:false})
    s.state=s.states[state]
    await s.restart()
    await s.Queue.tick(true)
    assert.equal(s.watched,1)
    assert.equal(s.started.length+s.requests,0)
    const old=s.response
    old({statusCode:403})
    s.state=s.states.FAILED
    await s.Queue.tick(true)
    await tick()
    assert.equal(s.requests,1)
    assert.equal(s.item.tid,'job1')
    assert.equal(s.started.length,0)
    old({statusCode:403})
    assert.equal(s.Queue.sources.get('job1').denied(),false)
  }
})

test('a paused task does not renew or observe responses, and a late lookup cannot reattach after removal',async()=>{
  const paused=await scenario({expired:false})
  paused.state=paused.states.PAUSED
  await paused.restart()
  assert.equal(paused.watched+paused.started.length+paused.requests,0)
  paused.state=paused.states.RUNNING
  let release
  const lookup=new Promise(done=>{release=done})
  let first=true
  paused.lookup=()=>{if(first){first=false;return lookup}}
  const running=paused.Queue.tick(true)
  await tick()
  await paused.Queue.remove(paused.item)
  release()
  await running
  assert.equal(paused.Queue.all().length,0)
  assert.equal(paused.Queue.sources.size,0)
  assert.equal(paused.watched+paused.started.length+paused.requests,0)
})

test('a replacement colliding with another live task cannot remove either one',async()=>{
  const s=await scenario()
  s.initial.items.push({...s.initial.items[0],tid:'job1',file:randomUUID()+'_x',original:undefined,sourceExpired:false})
  s.collision='job1'
  await s.restart()
  const task=s.Queue.all().find(row=>row.tid==='job0')
  await s.Queue.resume(task)
  await tick()
  assert.equal(s.requests,1)
  assert.equal(task.tid,'job0')
  assert.equal(s.removed.length+s.started.length,0)
  assert.ok(new s.OriginalRecovery().valid(task))
})

async function refusedFastRange(){
  const s=await scenario({fast:true,expired:false})
  await s.restart()
  s.refuse=true
  await s.Queue.resume(s.item)
  await tick()
  assert.deepEqual(s.observed,[[8,'https://cdn.quark.cn/old'],[1,'https://cdn.quark.cn/new']])
  assert.deepEqual(s.grants,[true])
  assert.equal(s.item.sourceExpired,true)
  assert.equal(s.item.fast,false)
  s.initial=JSON.parse(s.read())
  return s
}

test('after Quark falls back, an empty unstarted range reservation resumes one lane with a fresh ordinary grant', async()=>{
  const s=await refusedFastRange()
  assert.equal(s.item.rangeLanes,1)
  await s.restart()
  assert.equal(s.item.phase,s.Phase.Paused)
  assert.equal(s.requests,1)
  await s.Queue.resume(s.item)
  await tick()
  assert.deepEqual(s.grants,[true,false])
  assert.deepEqual(s.observed.slice(2),[[1,'https://cdn.quark.cn/new']])
  assert.equal(s.started.length+s.removed.length,0)
  assert.equal(s.item.tid,'job0')
  assert.equal(s.pin,0)
})

test('single fallback proof cannot authorize ordinary initialized, used, changed or nonempty reservations',async()=>{
  for(const kind of ['ordinary','pretend','fast','denial','state','partial','local','checkpoint','wrong-config',
    'late-state','late-checkpoint']){
    const s=['ordinary','pretend','fast'].includes(kind)?
      await scenario({fast:kind==='fast'}):await refusedFastRange()
    const saved=s.initial.items[0]
    if(['ordinary','pretend','fast'].includes(kind)){
      s.state=s.states.INITIALIZED
      saved.rangeLanes=kind==='ordinary'?0:1
      saved.rangeMode='manual'
      saved.rangeReason='manual-single'
      saved.fast=false
    }
    if(kind==='denial')saved.sourceExpired=false
    if(kind==='state')s.state=s.states.FAILED
    if(kind==='partial')s.partial=1
    if(kind==='local')saved.received=1
    if(kind==='checkpoint')s.addCheckpoint()
    if(kind==='wrong-config')s.configs.get('job0').saveas+='-other'
    if(kind==='late-state')s.lookup=()=>{s.state=s.states.RUNNING}
    if(kind==='late-checkpoint')s.lookup=()=>s.addCheckpoint()
    const previous=s.requests
    await s.restart()
    await s.Queue.resume(s.item).catch(()=>{})
    await tick()
    assert.equal(s.requests,previous,kind)
    assert.equal(s.started.length+s.removed.length,0,kind)
    if(kind==='ordinary')assert.match(s.item.detail,/已保留/)
  }
})

test('an OS handoff retires the original fast range proof before start, or stops if saving fails',async()=>{
  for(const fail of [true,false]){
    const s=await scenario({fast:true,expired:false})
    const saved=s.initial.items[0]
    saved.rangeLanes=0
    saved.transport='system'
    saved.rangeReason='system-owned'
    await s.restart()
    const recovery=new s.OriginalRecovery()
    assert.ok(recovery.rangeOwner(s.item))
    s.fail=fail
    await s.Queue.resume(s.item)
    assert.equal(s.started.length,fail?0:1)
    assert.equal(s.removed.length+s.requests,0)
    assert.equal(recovery.rangeOwner(s.item),fail)
    assert.ok(recovery.valid(s.item))
    if(!fail)assert.equal(recovery.rangeOwner(JSON.parse(s.read()).items[0]),false)
  }
})
