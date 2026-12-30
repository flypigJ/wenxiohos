// Timing and callback boundaries only, without files, contents, requests,
// permissions or account data.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { providers } from '../entry/src/main/ets/core/Providers.ts'

const source=['UploadParts.ts','UploadSession.ets','UploadTask.ets'].map(name=>readFileSync(new URL(
  '../entry/src/main/ets/cloud/uploads/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('Date','rcp','sendFile','UploadFile','UploadSelection','hash','util','supportsRapid','reuseOriginal',
  stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn {UploadTask,UploadSession,UploadLocks}')
const gate=()=>{
  let finish
  const pending=new Promise(resolve=>{finish=resolve})
  return {finish,pending}
}

function state(){
  const clock={now:()=>clock.time,time:1000}
  let valid=true
  const calls=[]
  const rcp={Request:class {},createSession({requestConfiguration:{tracing:{httpEventsHandler}}}){
    const {pending,finish}=gate()
    calls.push({emit:httpEventsHandler.onUploadProgress,finish})
    return {fetch:async()=>{await pending;throw Error('ended')},close(){}}
  }}
  const {UploadTask,UploadSession,UploadLocks}=load(clock,rcp,
    (session,file)=>{session.progress=file.progress;return session.gate.pending},
    class {constructor(_handle,_stat,_check,progress){this.progress=progress}},
    class {},{createHash:()=>({update(){},digest:()=>''})},{TextEncoder:class {encodeInto(){return {}}}},()=>true,async()=>true)
  const live=()=>valid
  const task=(owner='',binding=undefined)=>{
    const data={name:'',bytes:65536,valid:live,cancel(){}}
    const row=new UploadTask('','','',data,'',live,new UploadLocks(),'','',binding,0,owner)
    row.running=true
    row.queued=false
    return row
  }
  const session=row=>{
    const value=Object.assign(Object.create(UploadSession.prototype),
      {api:providers[0].home,checkAccount:async()=>{},current:live,gate:gate(),clients:new Set()})
    row.session=value
    return value
  }
  const sending=row=>{
    const current=session(row)
    const pending=row.send(current,undefined,undefined,'',()=>{})
    return {current,finish:async()=>{current.gate.finish();await pending}}
  }
  const request=async(current,tracked=true)=>{
    const done=current.transmit(true,'PUT',current.api,{},'',tracked?()=>{}:undefined)
    const failure=assert.rejects(done,/network|account|cancel/)
    await Promise.resolve()
    const call=calls.at(-1)
    return {emit:call.emit,close:async()=>{call.finish();await failure}}
  }
  const reading=row=>{
    const current=session(row)
    const {finish,pending}=gate()
    let emit,reuse
    row.source.prepare=(_check,report,rapid)=>{emit=report;reuse=rapid;return pending}
    const result=row.download(row.source,current,()=>{})
    return {emit,reuse,close:async()=>{finish();await result}}
  }
  const rates=row=>[row.snapshot().uploadRate??0,row.snapshot().downloadRate??0]
  return {clock,task,sending,request,reading,rates,revoke:()=>{valid=false}}
}

test('cancellation between account validation and client registration never starts a payload or leaks a meter',async()=>{
  for(const reason of ['cancel','account']) {
    let sends=0,closed=0,meters=0,valid=true
    const rcp={Request:class {},createSession:()=>({
      async fetch(){sends++; throw Error('unexpected')},close(){closed++}
    })}
    const {UploadSession}=load(Date,rcp)
    const session=Object.assign(Object.create(UploadSession.prototype),{
      clients:new Set(),api:providers[0].home,current:()=>valid,
      async checkAccount(){queueMicrotask(()=>{if(reason==='cancel')session.abortParts();else valid=false})},
      openMeter(){meters++;return {close(){meters--},sample(){}}}
    })
    await assert.rejects(session.transmit(true,'PUT',session.api,{},'',()=>{}),new RegExp(reason))
    assert.equal(sends,0)
    assert.equal(session.clients.size,0)
    assert.equal(meters,0)
    assert.equal(closed,1)
  }
})

test('only RCP upload byte deltas count, independent of reserved offsets, checks and receipts',async()=>{
  const {clock,task,sending,request,rates}=state()
  const row=task()
  const {current,finish}=sending(row)
  current.progress({phase:'检查文件',done:1024,total:65536})
  clock.time+=600
  current.progress({phase:'正在上传',done:32768,total:65536})
  const preflight=await request(current,false)
  preflight.emit(8000,0)
  clock.time+=500
  preflight.emit(8000,2000)
  assert.deepEqual(rates(row),[0,0])
  await preflight.close()
  const part=await request(current)
  part.emit(8000,512)
  clock.time+=500
  part.emit(8000,1536)
  assert.deepEqual(rates(row),[2048,0])
  current.progress({phase:'正在确认',done:65536,total:65536})
  clock.time+=500
  part.emit(8000,5000)
  assert.deepEqual(rates(row),[0,0])
  await part.close()
  await finish()
})

test('a directory sums simultaneous streams in each direction and discards completed and stale bytes',async()=>{
  const {clock,task,sending,reading,request,rates}=state()
  const parent=task(),upload=task(),copy=task(),other=task()
  parent.workers=new Set([upload,copy,other])
  const {current,finish}=sending(upload)
  const a=await request(current),b=await request(current)
  const reader=reading(copy),next=reading(other)
  a.emit(8192,0)
  b.emit(8192,0)
  reader.emit(0)
  next.emit(0)
  clock.time+=1000
  a.emit(8192,2048)
  b.emit(8192,1024)
  reader.emit(1024)
  next.emit(4096)
  assert.deepEqual(rates(parent),[3072,5120])
  await a.close()
  next.emit(65536)
  assert.deepEqual(rates(parent),[1024,1024])
  clock.time+=2000
  b.emit(8192,1024)
  reader.emit(1024)
  assert.deepEqual(rates(parent),[0,0])
  await reader.close()
  await next.close()
  await b.close()
  await finish()
  reader.emit(8000)
  a.emit(8192,7000)
  assert.deepEqual(rates(parent),[0,0])
})

test('bytes never span a failed attempt, a malformed counter, a pause or a lost account',async()=>{
  const {clock,task,sending,request,rates,revoke}=state()
  const row=task()
  const {current,finish}=sending(row)
  for(const invalid of [[9000,4000],[8192,64],[8192,9000],[8192,NaN],[8192,0.5]]){
    const part=await request(current)
    part.emit(8192,1024)
    assert.deepEqual(rates(row),[0,0])
    clock.time+=1000
    part.emit(8192,2048)
    assert.deepEqual(rates(row),[1024,0])
    part.emit(...invalid)
    assert.deepEqual(rates(row),[0,0])
    await part.close()
    clock.time+=1000
    part.emit(8192,4096)
    assert.deepEqual(rates(row),[0,0])
  }
  const last=await request(current)
  last.emit(8192,0)
  clock.time+=500
  last.emit(8192,1024)
  assert.deepEqual(rates(row),[2048,0])
  row.stop('pause')
  assert.deepEqual(rates(row),[0,0])
  await last.close()
  await finish()
  const another=task()
  const active=sending(another)
  const part=await request(active.current)
  part.emit(8192,0)
  clock.time+=1000
  part.emit(8192,512)
  assert.deepEqual(rates(another),[512,0])
  revoke()
  assert.deepEqual(rates(another),[0,0])
  await part.close()
  await active.finish()
})

test('restored progress, rapid success, and a late read from an earlier run never supply a speed',async()=>{
  const {clock,task,reading,rates}=state()
  const row=task('1')
  assert.equal(row.snapshot().ownerId,'1')
  assert.equal(task('1',{ownerId:'2'}).snapshot().ownerId,'2')
  row.verified=row.done=32768
  const old=reading(row)
  clock.time+=1000
  assert.equal(await old.reuse(''),true)
  await old.close()
  assert.deepEqual(rates(row),[0,0])
  const next=reading(row)
  next.emit(0)
  clock.time+=1000
  old.emit(16384)
  assert.deepEqual(rates(row),[0,0])
  next.emit(2048)
  assert.deepEqual(rates(row),[0,2048])
  await next.close()
  assert.deepEqual(rates(row),[0,0])
})

test('one completion, a clock rollback or a prior request cannot create or revive a rate',async()=>{
  const {clock,task,sending,request,rates}=state()
  const row=task()
  const {current,finish}=sending(row)
  const short=await request(current)
  short.emit(8192,8192)
  assert.deepEqual(rates(row),[0,0])
  await short.close()
  const next=await request(current)
  next.emit(8192,0)
  clock.time+=499
  next.emit(8192,1200)
  assert.deepEqual(rates(row),[0,0])
  clock.time++
  next.emit(8192,1500)
  assert.deepEqual(rates(row),[3000,0])
  clock.time-=100
  assert.deepEqual(rates(row),[0,0])
  clock.time+=1000
  next.emit(8192,7000)
  assert.deepEqual(rates(row),[0,0])
  await next.close()
  await finish()
})
