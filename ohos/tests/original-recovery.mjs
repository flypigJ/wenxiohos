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
  'transfers/DriveRanges.ets','transfers/OriginalFileCheck.ets','transfers/Queue.ets','cloud/OriginalRecovery.ets']
  .map(src).join('\n')
const build=new Function('request','AccountStore','hash','util','fs','WifiAccess','TemporaryCopies',
  'originalStamp','validOriginalStamp','reopenOriginal','RangePool',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {Queue,Download,OriginalRecovery,Phase,DriveRanges,SourceRequest}')
const bytes=184544
const unchanged='o1r'+('.'+'a'.repeat(64)).repeat(3)
const sibling='o1r'+('.'+'b'.repeat(64)).repeat(3)
const owner='local-owner'
const root='/app/transfers'
const tick=()=>new Promise(done=>setImmediate(done))
async function scenario({copy=false,original=true,range=false,expired=true,fast=false}={}){
  const bytes=fast ? 32*1024*1024 : 184544
  const s={active:owner,receipt:'c'.repeat(64),requests:0,configs:new Map(),started:[],removed:[],pin:0,partial:0,
    cancelled:0,shown:[],writes:0,revision:0,
    paused:[],watched:0,handles:0,observed:[],grants:[]}
  const data=new Map([[root,'']])
  const fs={OpenMode:{},accessSync:key=>data.has(key),openSync:fd=>({fd}),fsyncSync(){},closeSync(){},
    writeSync(fd,b){if(s.fail)throw Error('storage');s.writes++;data.set(fd,Buffer.from(b).toString());return b.byteLength},
    readTextSync:key=>data.get(key),statSync:key=>({size:data.get(key).length,ino:s.inode??12n,mtimeNs:1n,ctimeNs:2n,isFile:()=>true}),
    renameSync(a,b){data.set(b,data.get(a));data.delete(a)},
    async open(fd){return {fd}},async fsync(){},async close(){},async rename(a,b){this.renameSync(a,b)},
    unlinkSync:p=>{if(s.acceptNewSource&&p.endsWith('.part.ranges')){data.delete(p);return}throw Error('must not erase a partial')}}
  const store={onRevoked(){},ownerId:()=>s.legacy?'':s.active,downloadId:()=>s.active,expired:()=>false,
    canRelogin:()=>!s.unverified,
    async expire(platform){ (s.expired ??= []).push(platform) },
    watching(){const before=s.active,revision=s.revision;return ()=>before===s.active&&revision===s.revision},ownerAvailable:()=>true}
  const State={INITIALIZED:1,PAUSED:2,FAILED:3,COMPLETED:4,STOPPED:5,REMOVED:6,WAITING:7,RUNNING:8,RETRYING:9}
  s.states=State
  const agent={State,Mode:{BACKGROUND:0},Action:{DOWNLOAD:0},Network:{WIFI:1,ANY:2},
    async create(_,config){
      const tid=s.collision || 'job'+s.configs.size
      if(!s.configs.has(tid))s.configs.set(tid,config)
      await s.creating?.(tid)
      return {tid}
    },
    async show(tid){s.shown.push(tid);return {tid:s.reportId??tid,action:0,saveas:s.reportPath,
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
  function fresh(){return build({agent},store,hash,util,fs,wifi,{originalReceipt:()=>s.receipt},
    (_p,_o,_dirs,row)=>row.id==='second'?sibling:row.id==='unknown'?'':unchanged,k=>k===unchanged||k===sibling,
    (platform,oid,stamp,size,temp,_batch,first)=>async (current,register,reuse)=>{
      assert.equal(platform,'quark');assert.equal(oid,owner);assert.ok(stamp===unchanged||stamp===sibling)
      assert.equal(temp,s.temp);assert.equal(size,bytes);assert.ok(current());assert.equal(s.pin,1)
      register?.(()=>s.cancelled++)
      s.requests++
      s.grants.push(reuse)
      if (reuse && first?.()) s.sends = (s.sends ?? 0) + 1
      await s.during?.()
      return {url:s.url??'https://cdn.quark.cn/new',headers:{'X-Test':'fresh-header'},bytes:s.size??bytes,fast:s.forceFast}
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
      s.applied={done:this.done,tag:this.validator,probe:this.complete.has(-1),first:this.complete.has(0)}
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
  s.complete=row=>data.set(root+'/'+row.file,{length:row.expectedSize})
  s.addCheckpoint=()=>data.set(root+'/'+s.initial.items[0].file+'.part.ranges','verified')
  s.partialRecord=async(tag='"original"')=>{
    await s.restart()
    const job=s.Queue.fast.get('job0')
    const part=root+'/'+s.item.file+'.part'
    s.item.total=s.item.expectedSize
    job.checkpoint=part+'.ranges'
    job.validator=tag
    job.complete.add(-1)
    job.complete.add(0)
    job.done=job.probe+job.block
    data.set(part,{length:job.done})
    await job.save(part,true)
    const row=s.initial.items[0]
    row.sourceExpired=true
    row.received=job.done
    const key=job.checkpoint
    return {done:job.done,record:()=>data.get(key),set:v=>data.set(key,v),part,cut:()=>data.set(part,{length:job.probe})}
  }
  return s
}

async function personalBatch() {
  const s=await scenario({fast:true})
  s.initial.items=[]
  s.configs.clear()
  await s.restart()
  const q=s.Queue
  q.options().concurrency=1
  q.options().quarkFast=false
  q.options().byDrive.quark=4
  q.options().retryLimit=0
  s.add=(id='first',destination,extra={})=>{
    const name=id+'.pdf'
    return q.planOriginal('quark',owner,
      {file:{id,bytes:32*1024*1024,name,grant:'private-item',...extra},path:[{id:'private-folder'}]},
      {id:'group',title:'Folder',path:'Folder/'+name,safePath:['Folder',name]},()=>true,destination)
  }
  s.finish=(added=1,stopped=false)=>q.finishBatch('group',{added,failed:0,stopped,emptyPaths:[]})
  s.snapshot=()=>{s.initial=JSON.parse(s.read())}
  return s
}

test('Quark self-transfer preference and legacy owners keep the original route; plans never promote to fast',async()=>{
  const s=await personalBatch()
  const q=s.Queue
  q.options().quarkFast=true
  assert.equal(await s.add(),false)
  s.finish(0,true)
  q.options().quarkFast=false
  s.legacy=true
  assert.equal(await s.add(),false)
  s.legacy=false
  assert.equal(s.requests+s.configs.size+q.drafts.size,0)
  assert.equal(await s.add(),true)
  q.options().quarkFast=true
  s.finish()
  s.snapshot()
  await s.restart()
  assert.equal(s.requests,0)
  await s.Queue.resume(s.item)
  await tick()
  assert.deepEqual(s.grants,[false])
  assert.equal(s.item.fast,false)
})

test('Quark checks a verified original before a live batch can send, and releases abandoned grants',async()=>{
  const s=await personalBatch()
  const q=s.Queue
  q.options().quarkFast=true
  q.tick=async()=>{}
  const folder={id:'chosen',uri:'selected'}
  q.index.folders.push(folder)
  q.selections.set('selection',{folder,current:()=>true})
  assert.equal(await s.add(),false)
  await assert.rejects(selectOriginal(s),/下载列表/)
  s.finish(0,true)
  await assert.rejects(s.add('first','gone'),/目录/)
  assert.equal(await s.add('first','selection'),false)
  const file={id:'first',name:'first.pdf',bytes:32*1024*1024}
  await q.add('https://cdn.quark.cn/first',file.name,{},
    {id:'group',title:'Folder',path:file.name,safePath:[file.name]},file.bytes,'quark',owner,()=>true,
    async()=>{},true,'','',{file,path:[{id:'private-folder'}]},'selection')
  s.finish()
  const row=q.all()[0]
  assert.equal(row.folderId,'chosen')
  await assert.rejects(s.add(),/下载列表/)
  await assert.rejects(selectOriginal(s),/下载列表/)
  assert.equal(await s.add('second',undefined,{name:file.name}),false)
  assert.equal(await s.add('unknown'),false)
  s.finish(0,true)
  assert.equal(s.configs.size,1)
  s.complete(row)
  q.checkFile(row)
  assert.equal(row.phase,s.Phase.Done)
  assert.equal(await s.add(),false)
  s.finish(0,true)
  assert.equal(await selectOriginal(s),true)
  await assert.rejects(s.add(),/下载列表/)
})

test('personal folders commit together, preserve the selected folder and prepare only the next available slot',async()=>{
  const s=await personalBatch()
  const q=s.Queue
  const folder={id:'chosen',uri:'selected'}
  q.index.folders.push(folder)
  q.selections.set('selection',{folder,current:()=>true})
  const before=s.writes
  assert.equal(await s.add('unknown'),false)
  assert.equal(await s.add('first',undefined,{exactBytes:false}),false)
  await assert.rejects(s.add('first','gone'),/目录/)
  assert.equal(await s.add('first','selection'),true)
  await assert.rejects(s.add('first'),/下载列表/)
  assert.equal(await s.add('second','selection'),true)
  await q.closeFolder('selection')
  assert.equal(s.writes,before)
  assert.equal(s.requests+s.configs.size+q.all().length,0)
  assert.equal(s.finish(2),true)
  assert.equal(s.writes,before+1)
  assert.equal(s.requests,0)
  assert.deepEqual(q.index.items.map(item=>item.folderId),['chosen','chosen'])
  const [first,second]=q.index.items
  assert.equal(first.batchAdded,2)
  assert.equal(first.plannedLanes,4)
  assert.equal(first.retryLimit,0)
  assert.ok(!/private-item|private-folder|https:|fresh-header/.test(s.read()))
  q.options().byDrive.quark=1
  await q.tick()
  await tick()
  assert.deepEqual(s.grants,[false])
  assert.deepEqual([...s.configs.keys()],['job0'])
  assert.equal(first.tid,'job0')
  assert.equal(first.rangeLanes,4)
  assert.equal(first.folderId,'chosen')
  assert.equal(second.phase,s.Phase.Ready)
  assert.equal(q.fast.has(first.tid),true)
  assert.equal(q.originals.valid(first),true)
  assert.equal(s.pin,0)
  await assert.rejects(s.add('first'),/下载列表/)
  assert.ok(!/private-item|private-folder|https:|fresh-header/.test(s.read()))
  await q.tick()
  await tick()
  assert.deepEqual(s.observed,[[4,'https://cdn.quark.cn/new']])
  assert.equal(s.started.length,0)
})

test('completed enumeration and interrupted preparation both restore locally and wait for an explicit resume',async()=>{
  const s=await personalBatch()
  await s.add()
  assert.equal(s.finish(),true)
  s.snapshot()
  for(const phase of [s.Phase.Ready,s.Phase.Waiting]){
    s.initial.items[0].phase=phase
    await s.restart()
    assert.equal(s.item.phase,s.Phase.Paused)
  }
  assert.deepEqual(s.shown,[])
  assert.equal(s.requests+s.configs.size,0)
  s.active='different'
  await assert.rejects(s.Queue.resume(s.item),/账号/)
  assert.equal(s.requests+s.configs.size,0)
  s.active=owner
  await s.Queue.resume(s.item)
  await tick()
  assert.equal(s.item.tid,'job0')
  assert.equal(s.item.rangeLanes,4)
  assert.deepEqual(s.grants,[false])
})

test('stopping the batch or switching owners before commit leaves no active request', async()=>{
  for (const stop of [true,false]) {
    const s=await personalBatch()
    await s.add()
    if (!stop) s.revision++
    s.finish(1,stop)
    await s.Queue.tick()
    assert.equal(s.Queue.all()[0].phase,s.Phase.Paused)
    assert.equal(s.requests+s.configs.size+s.shown.length,0)
    await s.Queue.remove(s.Queue.all()[0])
    assert.equal(s.removed.length,0)
  }
})

test('a first system reservation stays bound through account change, restart and explicit resume',async()=>{
  const s=await personalBatch()
  s.Queue.options().byDrive.quark=1
  await s.add()
  s.finish()
  const row=s.Queue.all()[0]
  s.creating=()=>{s.active='different'}
  await s.Queue.tick()
  await tick()
  assert.equal(row.phase,s.Phase.Paused)
  assert.deepEqual(s.removed,['job0'])
  s.active=owner
  s.creating=undefined
  await s.Queue.resume(row)
  await tick()
  assert.equal(row.tid,'job1')
  assert.equal(row.rangeLanes,0)
  assert.equal(row.rangeReason,'manual-single')
  s.snapshot()
  await s.restart()
  assert.equal(s.item.phase,s.Phase.Paused)
  assert.deepEqual(s.started,[])
  s.active='different'
  await assert.rejects(s.Queue.resume(s.item),/账号/)
  s.active=owner
  await s.Queue.resume(s.item)
  assert.deepEqual(s.started,['job1'])
  assert.equal(s.requests,2)
  assert.equal(s.item.requireOwner,undefined)
})

test('an offline, changed or unconfirmed original remains retryable without creating a download',async()=>{
  for(const fault of ['offline','owner','revision','size','url','fast','unavailable']){
    const s=await personalBatch()
    await s.add()
    s.finish()
    const row=s.Queue.all()[0], id=row.tid
    if(fault==='offline')s.offline=true
    if(fault==='size')s.size=555
    if(fault==='url')s.url=''
    if(fault==='fast')s.forceFast=true
    if(fault==='owner')s.during=()=>{s.active='different'}
    if(fault==='revision')s.during=()=>{s.revision++}
    if(fault==='unavailable')s.during=()=>{throw Error('private-provider-message')}
    await s.Queue.tick()
    await tick()
    assert.equal(row.phase,['offline','owner','revision'].includes(fault)?s.Phase.Paused:s.Phase.Failed,fault)
    assert.equal(row.tid,id)
    assert.equal(s.pin+s.configs.size+s.started.length,0)
    assert.ok(!s.read().includes('private-provider-message'))
    Object.assign(s,{offline:false,size:undefined,url:undefined,forceFast:false,active:owner,during:undefined})
    await s.Queue.resume(row)
    await tick()
    assert.equal(row.tid,'job0',fault)
    assert.equal(s.pin,0)
    assert.ok(s.grants.every(fast=>fast===false))
  }
})

test('pause and removal interrupt lookups and cannot publish handles returned after a retry',async()=>{
  for(const waiting of ['during','creating']){
    for(const action of ['pause','remove']){
      const s=await personalBatch()
      await s.add()
      s.finish()
      const row=s.Queue.all()[0]
      let complete
      s[waiting]=()=>new Promise(resolve=>{complete=resolve})
      await s.Queue.tick()
      await tick()
      assert.ok(complete)
      await s.Queue[action](row)
      await tick()
      if(waiting==='during')assert.equal(s.cancelled,1)
      assert.equal(s.pin,0)
      assert.equal(s.shown.length+s.started.length,0)
      if(action==='pause'){
        assert.equal(row.phase,s.Phase.Paused)
        s[waiting]=undefined
        await s.Queue.resume(row)
        await tick()
      }
      complete()
      await tick()
      assert.deepEqual(s.removed,waiting==='creating'?['job0']:[])
      assert.deepEqual(s.Queue.all().map(item=>item.tid),action==='pause'?[waiting==='creating'?'job1':'job0']:[])
      assert.equal(s.pin,0)
    }
  }
})

test('batch storage rollback, rejected reservations and altered plans never launch or remove an unrelated task',async()=>{
  const s=await personalBatch()
  await s.add()
  s.fail=true
  assert.equal(s.finish(),false)
  assert.equal(s.Queue.all().length,0)
  s.fail=false
  await s.add()
  s.finish()
  const row=s.Queue.all()[0], local=row.tid
  s.snapshot()
  s.creating=()=>{s.fail=true}
  await s.Queue.tick()
  await tick()
  assert.equal(row.phase,s.Phase.Failed)
  assert.equal(row.tid,local)
  assert.deepEqual(s.removed,['job0'])
  assert.equal(s.Queue.originals.valid(row),true)
  s.fail=false
  s.creating=undefined
  s.collision=local
  await s.Queue.resume(row)
  await tick()
  assert.equal(row.tid,local)
  assert.deepEqual(s.removed,['job0'])
  s.initial.items[0].plannedLanes=8
  await s.restart()
  assert.equal(s.item.phase,s.Phase.Paused)
  await assert.rejects(s.Queue.resume(s.item),/核对/)
  await s.Queue.remove(s.item)
  assert.equal(s.Queue.all().length,0)
  assert.deepEqual(s.removed,['job0'])
  assert.deepEqual(s.shown,[])
})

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

async function selectOriginal(s, id = 'first') {
  return s.Queue.planOriginal('quark', owner, {
    file:{id,bytes:32*1024*1024,name:'one.pdf',grant:'private-item'},path:[{id:'private-folder'}]
  }, undefined, () => true)
}

test('a single selection is durable and visible before any address lookup, without becoming a group',async()=>{
  const s=await personalBatch()
  const q=s.Queue
  assert.equal(await selectOriginal(s,'unknown'),false)
  s.fail=true
  await assert.rejects(selectOriginal(s), /保存|空间/)
  assert.equal(q.all().length,0)
  s.fail=false
  assert.equal(await selectOriginal(s),true)
  const row=q.all()[0]
  assert.equal(row.batchId,'')
  assert.equal(row.phase,s.Phase.Ready)
  assert.equal(row.systemFolder,true)
  assert.ok(q.originals.valid(row))
  assert.equal(s.requests+s.configs.size+q.drafts.size,0)
  assert.ok(!/private-item|private-folder|https:|fresh-header/.test(s.read()))
  await assert.rejects(selectOriginal(s),/下载列表/)
  await q.tick()
  await tick()
  assert.equal(row.tid,'job0')
  assert.equal(row.fast,false)
  assert.deepEqual(s.grants,[false])
  assert.equal(q.originals.valid(row),true)
})

test('a foreground Quark selection can use its initial self transfer exactly once and retains the fast lane setting',async()=>{
  const s=await personalBatch()
  const q=s.Queue
  q.options().quarkFast=true
  s.forceFast=true
  assert.equal(await selectOriginal(s),true)
  const row=q.all()[0]
  assert.equal(s.sends,undefined)
  q.options().byDrive.quark_fast=1
  await q.tick()
  await tick()
  assert.equal(s.sends,1)
  assert.equal(row.fast,true)
  assert.equal(row.rangeLanes,8)
  assert.ok(q.originals.rangeOwner(row))
  assert.equal(q.fast.has(row.tid),true)
  assert.equal(q.originals.valid(row),true)
  const refresh=q.originals.refresh(row,()=>true)
  await new s.SourceRequest().resolve(row,()=>true,refresh,()=>true)
  assert.equal(s.sends,1)
  assert.deepEqual(s.grants,[true,true])
})

test('a saved plan cannot give a retry, a later login or a restored process permission to send',async()=>{
  for(const mode of ['restart','pause','login','disabled','rejected','reconfigured']){
    const s=await personalBatch()
    const q=s.Queue
    q.options().quarkFast=true
    assert.equal(await selectOriginal(s),true)
    const row=q.all()[0]
    if(mode==='restart'){
      s.snapshot()
      await s.restart()
      assert.equal(s.item.phase,s.Phase.Paused)
      await s.Queue.resume(s.item)
    }else if(mode==='pause'){
      await q.pause(row)
      await q.resume(row)
    }else if(mode==='rejected'){
      s.size=1
      await q.tick()
      await tick()
      assert.equal(s.sends,1)
      assert.equal(row.phase,s.Phase.Failed)
      s.size=undefined
      await q.resume(row)
    }else{
      if(mode==='login')s.revision++
      if(mode==='disabled')q.options().quarkFast=false
      if(mode==='reconfigured'){
        q.configureSources(false,false,true,true)
        q.configureSources(true,false,true,true)
      }
      await q.tick()
    }
    await tick()
    assert.equal(s.sends??0,mode==='rejected'?1:0,mode)
    assert.equal(s.grants.at(-1),false,mode)
    assert.equal(s.Queue.all()[0].tid,'job0',mode)
  }
})

test('a confirmed expiry pauses the pending original and targets only its live screen or selected account',async()=>{
  for(const mode of ['matching','other','background','switched','generic','removed']){
    const s=await personalBatch()
    const q=s.Queue
    q.foreground=mode!=='background'
    const events=[]
    const old=q.onExpiredOriginal(()=>assert.fail('obsolete page'))
    const stop=q.onExpiredOriginal((platform,id)=>{
      events.push([platform,id])
      return mode==='matching'
    })
    old()
    if(mode==='removed')stop()
    s.during=()=>{if(mode==='switched')s.revision++;throw new Error(mode==='generic'?'网络超时':'登录已过期')}
    assert.equal(await selectOriginal(s),true)
    await q.tick()
    await tick()
    assert.equal(s.configs.size,0)
    assert.equal(q.all()[0].phase,mode==='generic'?s.Phase.Failed:s.Phase.Paused,mode)
    assert.deepEqual(events,['matching','other'].includes(mode)?[['quark',owner]]:[],mode)
    assert.deepEqual(s.expired??[],['other','removed','background'].includes(mode)?['quark']:[],mode)
  }
})

test('an expired original renewal pauses the same reservation, without treating CDN denials or an old session as a login',async()=>{
  for(const range of [false,true])for(const mode of ['active','background','switched','generic','denied','unverified']){
    const s=await scenario({copy:true,range})
    await s.restart()
    const q=s.Queue, row=s.item
    const saved=[row.tid,row.file,row.temporary,row.original]
    const events=[]
    q.foreground=mode!=='background'
    q.onExpiredOriginal((platform,id)=>{events.push([platform,id]);return true})
    s.unverified=mode==='unverified'
    s.during=()=>{
      if(mode==='switched')s.revision++
      if(mode==='denied'){s.url='https://cdn.quark.cn/old';s.size=bytes+1;return}
      throw Error(mode==='generic'?'网络超时':'登录已过期')
    }
    await q.batch([row],'resume')
    await tick()
    const label=mode+' '+(range?'range':'system')
    assert.equal(s.requests,1,label)
    assert.deepEqual([row.tid,row.file,row.temporary,row.original],saved,label)
    assert.equal(s.pin,0,label)
    assert.deepEqual(s.removed,[],label)
    assert.deepEqual(events,['active','unverified'].includes(mode)?[['quark',owner]]:[],label)
    assert.deepEqual(s.expired??[],mode==='background'?['quark']:[],label)
    if(['active','background'].includes(mode)){
      assert.equal(row.phase,s.Phase.Paused,label)
      assert.match(row.detail,/登录已过期/,label)
      assert.equal(JSON.parse(s.read()).items[0].phase,row.phase,label)
    }else if(mode==='unverified'){
      assert.equal(row.phase,s.Phase.Lost,label)
      assert.match(row.detail,/重新登录.+添加/,label)
    }
  }
})

test('a plan issued with no verifiable account cannot be resumed under another identity after expiry',async()=>{
  const s=await personalBatch()
  s.unverified=true
  s.during=()=>{throw Error('登录已过期')}
  assert.equal(await selectOriginal(s),true)
  await s.Queue.tick()
  await tick()
  const item=s.Queue.all()[0]
  assert.equal(item.phase,s.Phase.Lost)
  assert.match(item.detail,/重新登录.+添加/)
  s.snapshot()
  await s.restart()
  assert.equal(s.item.phase,s.Phase.Lost)
  assert.match(s.item.detail,/重新登录.+添加/)
  assert.equal((await s.Queue.batch([s.item],'resume')).applied,0)
  assert.equal(s.requests,1)
  assert.equal(s.configs.size,0)
  assert.deepEqual(s.removed,[])
  assert.equal((await s.Queue.batch([s.item],'remove')).applied,1)
  assert.equal(s.Queue.all().length,0)
})

test('an expired range reservation resumes only the same resource after a verified sign-in',async()=>{
  for(const mode of ['same','changed','tampered','legacy','date','short','busy','changed-after-open','wrong-owner','expired']){
    const s=await scenario({copy:true,range:true,expired:false})
    const c=await s.partialRecord(mode==='date'?'Mon, 01 Jan 2024 00:00:00 GMT':'"original"')
    const initial=c.record()
    assert.ok(initial,mode)
    assert.doesNotMatch(initial,/https|old-header|fresh-header|private-id|private-grant/i,mode)
    const value=JSON.parse(initial)
    if(mode==='tampered'){value.location='d'.repeat(64);c.set(JSON.stringify(value))}
    if(mode==='legacy'){delete value.location;delete value.check;c.set(JSON.stringify(value))}
    if(mode==='short')c.cut()
    if(mode==='busy')s.partial=1
    if(mode==='changed-after-open')s.lookup=()=>s.state=s.states.RUNNING
    if(mode==='wrong-owner')s.active='other'
    if(mode==='expired')s.during=()=>{throw Error('登录已过期')}
    const changed=mode==='changed'
    s.acceptNewSource=changed
    if(!changed)s.url='https://cdn.quark.cn/old'
    await s.restart()
    assert.equal(s.requests,0,mode)
    await s.Queue.batch([s.item],'resume')
    await tick()
    assert.equal(s.requests,['same','changed','expired'].includes(mode)?1:0,mode)
    assert.deepEqual(s.started,[],mode)
    assert.deepEqual(s.removed,[],mode)
    if(mode==='same'){
      assert.deepEqual(s.applied,{done:c.done,tag:'"original"',probe:true,first:true})
      assert.equal(c.record(),initial)
    }else if(changed){
      assert.equal(s.applied.done,0)
      assert.equal(s.applied.probe,false)
      assert.equal(s.applied.first,false)
      assert.equal(c.record(),undefined)
    }else{
      assert.equal(s.applied,undefined,mode)
      assert.ok(c.record(),mode)
    }
  }
})

test('document preview follows the exact committed original through OS handoff, completion and replacement',async()=>{
  const s=await personalBatch(),q=s.Queue
  const hint={file:{id:'first',name:'report.pdf',bytes:32*1024*1024,grant:'private-item'},path:[]}
  const receipt={}
  s.fail=true
  await assert.rejects(q.planOriginal('quark',owner,hint,undefined,()=>true,undefined,receipt),/保存|空间/)
  assert.equal(receipt.read,undefined)
  s.fail=false
  assert.equal(await q.planOriginal('quark',owner,hint,undefined,()=>true,undefined,receipt),true)
  const row=q.all()[0]
  assert.equal(receipt.read().state,'running')
  assert.equal(q.document('quark',owner,hint).read().state,'running')
  assert.equal(q.document('quark',owner,{...hint,file:{...hint.file,id:'second'}}),undefined)
  assert.equal(q.document('quark',owner,{...hint,file:{...hint.file,downloadBlocked:true}}),undefined)
  await q.tick()
  await tick()
  assert.equal(row.tid,'job0')
  row.phase=s.Phase.Paused
  assert.equal(receipt.read().state,'paused')
  row.phase=s.Phase.Failed
  assert.equal(receipt.read().state,'failed')
  s.complete(row)
  q.checkFile(row)
  assert.equal(row.phase,s.Phase.Done)
  assert.equal(receipt.read().path,q.path(row))
  assert.equal(q.document('quark',owner,hint).read().path,q.path(row))
  assert.equal(row.original,undefined)
  assert.ok(q.save())
  assert.ok(!s.read().includes(unchanged))
  s.inode=21n
  assert.equal(receipt.read(),undefined)
  assert.equal(q.document('quark',owner,hint),undefined)
  s.inode=12n
  s.revision++
  assert.equal(receipt.read(),undefined)
  s.active='another'
  assert.equal(q.document('quark',owner,hint),undefined)
  assert.equal(s.requests,1)
})

test('a live document receipt never follows an unrelated row even if the replacement has the same name and size',async()=>{
  const s=await personalBatch(),q=s.Queue,receipt={}
  q.tick=async()=>{}
  await q.add('https://cdn.quark.cn/file','report.pdf',{},undefined,bytes,'quark',owner,()=>true,
    undefined,false,'','',undefined,undefined,receipt)
  const row=q.all()[0]
  assert.equal(receipt.read().state,'running')
  s.complete(row)
  q.checkFile(row)
  assert.equal(receipt.read().state,'ready')
  s.inode=29n
  assert.equal(receipt.read(),undefined)
  s.inode=12n
  assert.equal(receipt.read().state,'ready')
  q.index.items=[{...row}]
  assert.equal(receipt.read(),undefined)
})
