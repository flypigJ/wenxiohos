import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const source = ['TransferModel.ts','Folder.ts'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/transfers/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const {FolderJob,sections,Phase} = new Function(stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {FolderJob,sections,Phase}')()
const dir = id => ({folder:true,id,name:id})
const file = id => ({folder:false,id,name:'a.mp4'})

test('Nested paths distinguish equal filenames, cycles and refused files are not successes',async()=>{
  const tree = {root:[dir('a'),dir('b'),dir('c'),dir('root')],a:[file(1)],b:[file(2),file(3)],c:[]}
  const pending = []
  const result = await new FolderJob().start('group','root',[dir('root')],async f=>tree[f.id],async(f,b)=>{
    if(f.id===3)throw new Error()
    pending.push(b.path)
  },()=>{})
  assert.deepEqual(pending,['root/a/a.mp4','root/b/a.mp4'])
  assert.deepEqual({...result},{added:2,empty:1,failed:2,stopped:false,reason:'目录重复或过深'})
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
