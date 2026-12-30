import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const source = ['TransferModel.ts','Folder.ts'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/transfers/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const {FolderJob,sections,Phase,batchName} = new Function(stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {FolderJob,sections,Phase,batchName}')()
const dir = id => ({folder:true,id,name:id})
const file = id => ({folder:false,id,name:'a.mp4'})

test('a terminal failure preserves queued work and counts the entire missing tail only once',async()=>{
  const task=new FolderJob()
  const attempted=[]
  const send=async f=>{attempted.push(f.id);if(f.id===2)throw Error('服务限流，请稍后重试')}
  const result=await task.start('batch','selection',[file(1),file(2),file(3)],async()=>[],send,()=>{},()=>true,
    error=>error.message.includes('限流'))
  task.interrupt(2,new Error('中断'))
  await task.start('batch','selection',[file(4),file(5)],async()=>[],send,()=>{})
  assert.deepEqual(attempted,[1,2])
  assert.equal(result.added,1)
  assert.equal(result.failed,4)
  assert.equal(result.stopped,true)
  assert.match(result.reason,/限流/)
})

test('Nested paths distinguish equal filenames, cycles and refused files are not successes',async()=>{
  const tree = {root:[dir('a'),dir('b'),dir('c'),dir('root')],a:[file(1)],b:[file(2),file(3)],c:[]}
  const pending = []
  const result = await new FolderJob().start('group','root',[dir('root')],async f=>tree[f.id],async(f,b)=>{
    if(f.id===3)throw new Error()
    pending.push(b.path)
  },()=>{})
  assert.deepEqual(pending,['root/a/a.mp4','root/b/a.mp4'])
  assert.deepEqual({...result},{added:2,empty:1,emptyPaths:[['root','c']],failed:2,stopped:false,reason:'目录重复或过深'})
})
test('Cancel during listing prevents submission of late results',async()=>{
  const job = new FolderJob()
  let calls=0
  const result=await job.start('id','root',[dir('root')],async()=>{job.cancel();return [file(1)]},
    async()=>{calls++},()=>{})
  assert.equal(calls,0)
  assert.ok(result.stopped)
})
test('Restored groups keep failures separate from completions and standalone tasks',()=>{
  const row={batchId:'g',batchTitle:'目录',received:12,total:12,phase:Phase.Done}
  const list=sections(JSON.parse(JSON.stringify([row,{...row,tid:'u',batchId:'',batchTitle:''},{...row,phase:Phase.Invalid}])))
  assert.equal(list.length,2)
  assert.equal(list[0].done,1)
  assert.equal(list[0].failed,1)
  assert.equal(list[1].title,'')
})

test('a blocked subfolder is never opened and its siblings can still join the queue',async()=>{
  const read=[], added=[]
  const result=await new FolderJob().start('batch','root',[dir('root')],async row=>{
    read.push(row.id)
    return row.id==='root'?[{...dir('forbidden'),downloadBlocked:true},{...file(1),downloadBlocked:true},file(2)]:[]
  },async row=>{added.push(row.id)},()=>{})
  assert.deepEqual(read,['root'])
  assert.deepEqual(added,[2])
  assert.equal(result.failed,2)
  assert.equal(result.added,1)
  assert.match(result.reason,/下载/)
})

test('collect a full 1001-file directory before enqueue; reject oversized or deep trees without a partial start',async()=>{
  const entries=Array.from({length:1001},(_,i)=>({...file(i),name:'n'+i}))
  let calls=0
  const result=await new FolderJob().start('g','root',[dir('root')],async()=>entries,async()=>{calls++},()=>{})
  assert.equal(result.added,1001)
  assert.equal(calls,1001)
  for(const mode of ['deep','large']){
    let started=0
    const roots=[file('first'),dir('1')]
    const list=async d=>mode==='deep'?[dir(String(Number(d.id)+1))]:
      Array.from({length:10000},(_,i)=>({...file(i),name:'n'+i}))
    await assert.rejects(new FolderJob().start('g','root',roots,list,async()=>{started++},()=>{}),/分批/)
    assert.equal(started,0)
  }
})

test('a revoked account or a cancelled scan never starts an earlier sibling or reads another directory',async()=>{
  for(const cancel of [true,false]){
    const job=new FolderJob(), opened=[], queued=[]
    let current=true
    const result=await job.start('g','root',[file('first'),dir('a'),dir('b')],async d=>{
      opened.push(d.id)
      if(cancel) job.cancel()
      else current=false
      return [file('second')]
    },async f=>queued.push(f),()=>{},()=>current)
    assert.deepEqual(opened,['a'])
    assert.deepEqual(queued,[])
    assert.ok(result.stopped)
  }
})

test('safe components are unambiguous after normalization and parent grants retain their original objects',async()=>{
  const root=dir('root'), one={...dir('one'),name:'A'}, two={...dir('two'),name:'a'}
  const long='长'.repeat(140)
  const nested={root:[one,two],one:[{...file(1),name:'..'}, {...file(2),name:'../danger'},
    {...file(3),name:'X.mp4'},{...file(4),name:'x.mp4'}, {...file(5),name:long+'a.pdf'},
    {...file(6),name:long+'b.pdf'}, {...file(7),name:'%2Fescape'}],two:[]}
  const queued=[]
  const result=await new FolderJob().start('g','root',[root],async d=>nested[d.id],
    async(f,b)=>queued.push(b),()=>{})
  assert.equal(result.added,7)
  assert.equal(result.empty,1)
  assert.equal(queued[0].parents[0],root)
  assert.equal(queued[0].parents[1],one)
  const names=new Set()
  for(const b of queued){
    assert.equal(b.safePath.length,3)
    const name=b.safePath.at(-1)
    assert.ok(!/[/\\%\x00-\x1f]/.test(name) && name!=='.' && name!=='..' && Buffer.byteLength(name)<255)
    names.add(name.toLowerCase())
  }
  assert.equal(names.size,7)
  assert.notEqual(result.emptyPaths[0][1].toLowerCase(),queued[0].safePath[1].toLowerCase())
  assert.match(queued[5].safePath.at(-1),/\.pdf$/)
})

test('a filtered group retains the whole progress denominator, unqueued failures and empty folders',()=>{
  const row={batchId:'g',batchTitle:'root',received:5,total:5,phase:Phase.Done}
  const all=[row,{...row,phase:Phase.Paused,received:1,batchFailed:2,batchStopped:true,batchEmptyPaths:[['root','empty']]}]
  const group=sections([row],all)[0]
  assert.deepEqual(group.items,[row])
  assert.equal(group.done,1)
  assert.equal(group.count,4)
  assert.equal(group.notAdded,2)
  assert.equal(group.failed,2)
  assert.equal(group.stopped,true)
  assert.deepEqual(group.emptyPaths,[['root','empty']])
  assert.equal(group.received,6)
})

test('safe names remain valid when checked again after a restart',()=>{
  for(const raw of ['. .a.txt','.. . ..  ', '\uD800x', 'a\uDC00', '汉'.repeat(71)+'😀.mp4']){
    const name=batchName(raw)
    assert.equal(batchName(name),name)
    assert.ok(name && !name.startsWith('.') && name.length<=72)
    assert.doesNotThrow(()=>encodeURIComponent(name))
  }
})

test('deleting a failed member makes the remaining files exportable without claiming the original folder is complete', () => {
  const kept = { batchId: 'g', batchTitle: 'root', received: 5, total: 5, phase: Phase.Done, batchAdded: 2 }
  const failed = { ...kept, phase: Phase.Failed, received: 0, batchAdded: undefined }
  assert.equal(sections([kept], [kept, failed])[0].removed, 0)
  const [group] = sections([kept])
  assert.equal(group.removed, 1)
  assert.equal(group.count, 1)
  assert.equal(group.done, 1)
  assert.equal(group.failed, 0)
  assert.equal(sections([{ ...kept, batchAdded: undefined }])[0].removed, 0)
})
