// Queue state and picker lifetimes only. Never create files, select a real
// folder, contact a provider, grant permissions or start an OS download.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { providers } from '../entry/src/main/ets/core/Providers.ts'

const read=name=>readFileSync(new URL('../entry/src/main/ets/transfers/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('DownloadDestination','request','util','fs',stripTypeScriptTypes(
  read('TransferModel.ts')+'\n'+read('Queue.ets'),{mode:'transform'})+
  '\nreturn {Queue,Phase,Delivery,recoverDelivery}')
const live=()=>true
const wait=()=>new Promise(resolve=>setImmediate(resolve))
const pause=()=>{
  let release
  const pending=new Promise(resolve=>{release=resolve})
  return {pending,release}
}

function state(){
  let id=0
  const s={released:[],committed:[],removed:[],issued:0,initial:{id:'initial'},fail:false}
  const boundary={
    async choose(){return {id:String(++id)}},
    same:(a,b)=>a.id===b.id,
    sharedSession:()=>false,
    async release(folder,keep){if(!keep.some(row=>boundary.same(row,folder)))s.released.push(folder.id)},
    async save(ctx,folder,row,current,commit){
      assert.ok(current())
      commit('')
      s.committed.push(folder.id)
    }
  }
  const agent={Mode:{BACKGROUND:0},Action:{DOWNLOAD:0},Network:{ANY:0,WIFI:1},
    async create(){const tid=String(++s.issued);await s.start?.();return {tid}},
    async remove(tid){s.removed.push(tid)}}
  const app=load(boundary,{agent},{generateRandomUUID:()=>String(++id)},{accessSync:()=>false})
  const q=app.Queue
  q.initialized=true
  q.tick=async()=>{}
  q.schedule=()=>{}
  q.save=()=>{
    if(s.fail)return false
    s.index=JSON.parse(JSON.stringify(q.index))
    return true
  }
  q.options().downloadFolder=s.initial.id
  q.index.folders.push(s.initial)
  const add=async(slot,current=live)=>q.add(providers[0].home,'1',{},undefined,0,'','',current,
    undefined,false,'','',undefined,slot)
  const drain=async()=>{
    q.scheduleDelivery()
    for(let n=0;n<20&&q.copying;n++)await wait()
    assert.equal(q.copying,false)
  }
  return {s,...app,boundary,add,drain}
}

test('one scan holds its grant across early completion, new defaults and unrelated concurrent adds',async()=>{
  const {s,Queue:q,Phase,add,drain}=state()
  const slot=await q.pickFolder()
  await add(slot)
  const first=q.all()[0]
  const folder=first.folderId
  assert.ok(folder&&folder!==s.initial.id)
  await add()
  assert.equal(q.all()[0].folderId,s.initial.id)
  first.phase=Phase.Done
  await drain()
  assert.deepEqual(s.committed,[folder])
  assert.deepEqual(s.released,[])
  assert.ok(await q.changeFolder(false,[],live))
  const next=q.options().downloadFolder
  assert.notEqual(next,folder)
  await add(slot)
  const last=q.all()[0]
  assert.equal(last.folderId,folder)
  await q.closeFolder(slot)
  await q.closeFolder(slot)
  await add()
  assert.equal(q.all()[0].folderId,next)
  assert.equal(q.options().downloadFolder,next)
  await drain()
  assert.deepEqual(s.released,[])
  last.phase=Phase.Done
  await drain()
  assert.deepEqual(s.committed,[folder,folder])
  assert.deepEqual(s.released,[folder])
  await assert.rejects(add(slot))
  assert.equal(s.issued,4)
})

test('picker cancellation, a late result, conflict or index failure leaves the default alone',async()=>{
  const {s,Queue:q,boundary,add,drain}=state()
  const gate=pause()
  let current=true
  boundary.choose=async()=>{await gate.pending;return {id:'late'}}
  const pending=q.pickFolder(()=>current)
  await wait()
  await assert.rejects(q.pickFolder())
  assert.equal(await q.changeFolder(true,[],live),false)
  await add()
  assert.equal(q.all()[0].folderId,s.initial.id)
  current=false
  gate.release()
  assert.equal(await pending,undefined)
  boundary.choose=async()=>undefined
  assert.equal(await q.pickFolder(),undefined)
  boundary.choose=async()=>{throw Error('denied')}
  await assert.rejects(q.pickFolder())
  boundary.choose=async()=>({id:'unsaved'})
  s.fail=true
  await assert.rejects(q.pickFolder())
  s.fail=false
  await drain()
  assert.deepEqual(s.released,['late','unsaved'])
  assert.equal(q.options().downloadFolder,s.initial.id)
  assert.deepEqual(q.index.folders,[s.initial])
})

test('expired handle and account switch during OS creation cannot silently use the default directory',async()=>{
  for(const reason of ['close','switch','failed','exception','closed-page','zero']){
    const {s,Queue:q,add,drain}=state()
    let current=true
    const token=await q.pickFolder(()=>{
      if(reason==='closed-page'&&!current)throw Error('closed')
      return current
    })
    const gate=pause()
    s.start=async()=>{await gate.pending;if(reason==='exception')throw Error('denied')}
    if(reason!=='zero'){
      const pending=add(token)
      await wait()
      if(reason==='close')await q.closeFolder(token)
      if(reason==='switch'||reason==='closed-page')current=false
      if(reason==='failed')s.fail=true
      gate.release()
      await assert.rejects(pending)
      if(reason!=='exception')assert.deepEqual(s.removed,['1'])
    }
    await q.closeFolder(token)
    await q.closeFolder()
    await drain()
    assert.equal(s.released.length,1,reason)
    assert.deepEqual(q.index.folders,[s.initial],reason)
    assert.equal(q.all().length,0)
    assert.equal(q.options().downloadFolder,s.initial.id)
    assert.doesNotMatch(JSON.stringify(q.index),/"(?:current|selections)":/)
  }
})

test('two concurrent batches may share one directory while keeping distinct handles',async()=>{
  const {s,Queue:q,boundary,add,drain}=state()
  boundary.same=(a,b)=>a.id===b.id||(a.id!==s.initial.id&&b.id!==s.initial.id)
  const a=await q.pickFolder()
  const b=await q.pickFolder()
  assert.notEqual(a,b)
  assert.equal(q.index.folders.length,2)
  await add(a)
  const row=q.all()[0]
  await q.closeFolder(a)
  await q.remove(row)
  await drain()
  assert.deepEqual(s.released,[])
  await assert.rejects(add(a))
  await add(b)
  const other=q.all()[0]
  assert.equal(row.folderId,other.folderId)
  await q.closeFolder(b)
  await q.remove(other)
  await drain()
  assert.deepEqual(s.released,[row.folderId])
})

test('choosing the current default survives a later default reset without leaking it to new ordinary tasks',async()=>{
  const {s,Queue:q,boundary,add,drain}=state()
  boundary.same=()=>true
  const token=await q.pickFolder()
  assert.equal(q.index.folders.length,1)
  assert.equal(await q.changeFolder(true,[],live),true)
  await drain()
  assert.equal(q.options().downloadFolder,undefined)
  assert.equal(s.released.length,0)
  await add(token)
  const selected=q.all()[0]
  assert.equal(selected.folderId,s.initial.id)
  await add()
  assert.equal(q.all()[0].folderId,undefined)
  await q.closeFolder(token)
  await q.remove(selected)
  await drain()
  assert.deepEqual(s.released,[s.initial.id])
})

test('a picker waits for an older grant to be released and rechecks the page before opening',async()=>{
  const {Queue:q,boundary,drain}=state()
  const token=await q.pickFolder()
  await drain()
  const gate=pause()
  let picks=0,live=true
  boundary.release=async()=>gate.pending
  boundary.choose=async()=>{picks++;return undefined}
  const releasing=q.closeFolder(token)
  const picking=q.pickFolder(()=>live)
  live=false
  gate.release()
  await releasing
  assert.equal(await picking,undefined)
  assert.equal(picks,0)
})

test('a persistent grant cannot deactivate a concurrent picker-only grant for the same URI',async()=>{
  for(const variant of ['persistent','session','cancelled']){
    const persistentFirst=variant==='persistent'
    const {s,Queue:q,boundary,drain}=state()
    boundary.sharedSession=(uri,rows)=>uri==='1'&&rows.some(other=>other.id==='session')
    const grants=[{id:'persistent',uri:'1'},{id:'session',uri:''}]
    if(!persistentFirst)grants.reverse()
    let active=true
    boundary.choose=async()=>{
      if(grants.length===1&&variant==='cancelled')active=false
      return grants.shift()
    }
    const a=await q.pickFolder()
    const b=await q.pickFolder(()=>active)
    assert.equal(b===undefined,variant==='cancelled')
    await q.closeFolder(persistentFirst?a:b)
    await drain()
    assert.deepEqual(s.released,[])
    await q.closeFolder(persistentFirst?b:a)
    await drain()
    assert.deepEqual(s.released,['session','persistent'])
    assert.deepEqual(q.index.folders,[s.initial])
  }
})

test('a cancelled page cannot retain a duplicate selection after handing back its redundant permission',async()=>{
  const {s,Queue:q,boundary,drain}=state()
  let current=true
  boundary.same=()=>true
  boundary.release=async()=>{current=false}
  assert.equal(await q.pickFolder(()=>current),undefined)
  await drain()
  assert.equal(q.selections.size,0)
  assert.equal(q.options().downloadFolder,s.initial.id)
})

test('an interrupted or failed permission release remains journaled for startup without a retry loop',async()=>{
  const {s,Queue:q,boundary,drain}=state()
  boundary.choose=async()=>({id:'unused',uri:'1'})
  let attempts=0,during
  boundary.release=async()=>{
    attempts++
    during=s.index
    throw Error('unavailable')
  }
  const slot=await q.pickFolder()
  await q.closeFolder(slot)
  await drain()
  assert.equal(attempts,1)
  assert.match(q.folderWarning,/撤销/)
  for(const recorded of [during,s.index]){
    const next=state()
    next.Queue.index=recorded
    await next.drain()
    assert.deepEqual(next.s.released,['unused'])
    assert.deepEqual(next.Queue.index.folders,[s.initial])
    assert.equal(next.Queue.options().downloadFolder,s.initial.id)
  }
  boundary.choose=async()=>({id:'selected',uri:'1'})
  boundary.release=async(folder,keep)=>{
    if(!keep.some(other=>other.uri===folder.uri))s.released.push(folder.id)
  }
  assert.equal(await q.changeFolder(false,[],live),true)
  await drain()
  assert.deepEqual(s.released,[s.initial.id])
  assert.equal(q.folderWarning,'')
  assert.deepEqual(q.index.folders.map(row=>row.id),['selected'])
  assert.equal(await q.changeFolder(true,[],live),true)
  await drain()
  assert.deepEqual(s.released,[s.initial.id,'selected'])
})

test('restart retains queued delivery and prunes a picker-only record without restoring a live handle',async()=>{
  for(const submitted of [true,false]){
    const first=state()
    const slot=await first.Queue.pickFolder()
    if(submitted)await first.add(slot)
    assert.ok(!first.s.index.folders.some(row=>row.id===slot))
    const restored=state()
    const {s,Queue:q,recoverDelivery,Phase,add,drain}=restored
    q.index=first.s.index
    for(const row of q.index.items)recoverDelivery(row,q.index.folders)
    await assert.rejects(add(slot))
    await drain()
    assert.equal(s.released.length,submitted?0:1)
    if(submitted){
      q.all()[0].phase=Phase.Done
      await drain()
      assert.equal(s.committed.length,1)
      assert.deepEqual(s.committed,s.released)
    }
    assert.equal(q.index.folders.length,1)
    assert.equal(q.options().downloadFolder,s.initial.id)
  }
})
