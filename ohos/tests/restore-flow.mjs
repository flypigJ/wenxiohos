// Real transfer state machine, synthetic listings only. No live file operations.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {driveFixture,loadDrive} from './support/drive.mjs'

const {ShareRestore,shareRestore,Tianyi,RecordDisk,restoreFiles}=loadDrive(
  ['Capabilities.ts','Restore.ts','drives/Tianyi.ts','drives/RecordDisk.ets'],
  ['ShareRestore','shareRestore','Tianyi','RecordDisk','restoreFiles'],{recordField:async()=> 'time'})
const a={id:'12',name:'report.txt',folder:false,bytes:42,download:''}
const b={id:'33',name:'photos',folder:true,bytes:0,download:''}
const target={id:'d',folder:true,name:'destination',grant:'101'}
const saved=[{...b,id:'new2',grant:'new2'},{...a,id:'new1',grant:'new1'}]
const input=(platform,items=[a,b])=>({items,platform,code:'A1c2',shareId:'999',ancestors:[],parent:'',token:''})

function fixture(platform='quark') {
  const state={writes:0,reads:0,verifications:0,current:true,before:[],after:[saved],result:['new1','new2']}
  const source={async prepareRestore(items){
    state.refresh?.()
    return input(platform,items)
  }}
  const drive={
    async list(parent){
      assert.equal(parent,target.id)
      state.reads++
      state.onRead?.()
      return state.writes?state.after.shift()??[]:state.before
    },
    async verifyDestination(parent,id) {
      state.verifications++
      assert.equal(platform,'baidu')
      assert.equal(parent,target.id)
      assert.equal(id,target.grant)
      if(state.replaced===state.verifications) throw new Error('目标已变化')
    },
    async restore(request,parent){
      state.writes++
      assert.equal(parent,target.id)
      if(platform==='baidu') assert.equal(request.destinationId,target.grant)
      state.onWrite?.()
      return state.result
    }
  }
  state.task=new ShareRestore()
  state.run=(items=[a,b])=>state.task.run(platform,source,drive,items,[],target.id,target,()=>state.current)
  return state
}

test('12 explicit save routes are independent of the share download matrix',async()=>{
  for(const id of ['quark','uc','pan115','baidu','tianyi','c139','aliyun','pan123','feijipan','xunlei','pikpak','guangya']){
    assert.equal(shareRestore(id),true)
    const s=fixture(id)
    s.after=[[],[saved[0]],saved]
    await s.run()
    assert.equal(s.writes,1)
    assert.equal(s.reads,4)
    await assert.rejects(s.run())
    assert.equal(s.writes,1)
  }
  for(const id of ['lanzou','ilanzou','wopan','ctfile','weiyun','github','direct']){
    const s=fixture(id)
    await assert.rejects(s.run())
    assert.equal(s.reads+s.writes,0)
  }
})

test('123 confirms matching file and directory numbers only for distinct kinds and fresh target entries',async()=>{
  const pair=[a,{...b,id:a.id}]
  const rows=pair.map(row=>({...row,id:'44'}))
  for(const mode of ['valid','other-provider','duplicate','replaced','mismatch','same-name']){
    const s=fixture(mode==='other-provider'?'quark':'pan123')
    s.after=[rows]
    s.result=['44','44']
    if(mode==='duplicate')s.after=[[rows[0],{...rows[1],folder:false}]]
    if(mode==='replaced')s.before=[{...rows[0],name:'present'}]
    if(mode==='mismatch')s.result=['44','45']
    if(mode==='same-name')s.before=[{...rows[0],name:'REPORT.TXT'}]
    if(mode==='valid')await s.run(pair)
    else await assert.rejects(s.run(pair))
    assert.equal(s.writes,mode==='same-name'?0:1)
  }
})

test('changed accounts, explicit limits and normalized name conflicts are stopped before any write',async()=>{
  for(const mode of ['blocked','account','late','same','repeated','folders','unicode']){
    const s=fixture()
    let items=[a,b]
    if(mode==='blocked')items=[{...a,restoreBlocked:true}]
    if(mode==='account')s.refresh=()=>{s.current=false}
    if(mode==='late')s.onRead=()=>{s.current=false}
    if(mode==='same')s.before=[{...a,name:'REPORT.TXT'}]
    if(mode==='repeated')items=[a,a]
    if(mode==='folders')s.before=[{...a,space:true,name:'choose'}]
    if(mode==='unicode')items=[{...a,name:'caf\u00e9'},{...b,name:'cafe\u0301'}]
    await assert.rejects(s.run(items))
    assert.equal(s.writes,0)
  }
})

test('unknown writes, partial tasks, duplicates, stale ids and type changes never replay or report success',async()=>{
  for(const mode of ['throw','account','partial','duplicate','id','bytes','folder','receipt','stale']){
    const s=fixture('baidu')
    if(mode==='throw')s.onWrite=()=>{throw new Error('lost reply')}
    if(mode==='account')s.onWrite=()=>{s.current=false}
    if(mode==='partial')s.after=[[saved[0]]]
    if(mode==='duplicate')s.after=[[...saved,saved[0]]]
    if(mode==='id')s.after=[[saved[0],{...saved[1],grant:'wrong'}]]
    if(mode==='bytes')s.after=[[saved[0],{...saved[1],bytes:43}]]
    if(mode==='folder')s.after=[[{...saved[0],folder:false},saved[1]]]
    if(mode==='receipt')s.result=['new1']
    if(mode==='stale')s.replaced=2
    await assert.rejects(s.run())
    await assert.rejects(s.run())
    assert.equal(s.writes,1)
    assert.equal(s.task.submitted,true)
  }
  const s=fixture('baidu')
  s.replaced=1
  await assert.rejects(s.run())
  assert.equal(s.writes,0)
})

test('Tianyi adds protected share cookies only to the explicit create, then checks the batch and every count',async()=>{
  const ok={taskId:'task',taskStatus:4,failedCount:0,successedCount:2,subTaskCount:2}
  const s=driveFixture(Tianyi,'tianyi',[{taskId:'task'},{taskStatus:1},ok],{cookie:true})
  assert.deepEqual(await s.drive.restore(input('tianyi'),'0'),[])
  const [first,...following]=s.calls
  assert.equal(first.payload.get('type'),'SHARE_SAVE')
  assert.equal(first.payload.get('targetFolderId'),'-11')
  assert.equal(first.payload.get('copyType'),'1')
  assert.equal(first.payload.get('shareId'),'999')
  assert.equal(first.tianyiCookie,'share_999=A1c2')
  assert.deepEqual(JSON.parse(first.payload.get('taskInfos')).map(f=>[f.fileId,f.isFolder]),[['12',0],['33',1]])
  assert.ok(following.every(c=>c.tianyiCookie===undefined&&c.payload.get('taskId')==='task'))
  for (const bad of [{failedCount:1},{taskId:'stale'},{successedCount:1},{taskStatus:2},{failedCount:null},{subTaskCount:5}]){
    const r=driveFixture(Tianyi,'tianyi',[{taskId:'task'},{...ok,...bad}])
    await assert.rejects(r.drive.restore(input('tianyi'),'87'))
    assert.equal(r.calls.length,2)
  }
  const x=driveFixture(Tianyi,'tianyi',[])
  await assert.rejects(x.drive.restore({...input('tianyi'),code:'bad;member=1'},'0'))
  assert.equal(x.calls.length,0)
})

test('Tianyi access code is restricted to the matching share and endpoint on the authenticated origin',async()=>{
  const calls=[]
  const rcp={Request:class{constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    createSession:()=>({close(){},async fetch(req){
      calls.push(req)
      return {statusCode:200,toString:()=>'{"taskId":"task"}'}
    }})}
  const {DriveTransport}=loadDrive(['drives/Transport.ets'],['DriveTransport'],
    {rcp,AccountStore:{confirm:async()=>true,valid:()=>true}})
  const call={method:'POST',path:'/api/open/batch/createBatchTask.action?noCache=1',
    body:'type=SHARE_SAVE&shareId=999',tianyiCookie:'share_999=A1c2'}
  const port=new DriveTransport({platform:'tianyi',cookie:true,access:'session=mock'})
  await port.send({...call,headers:{}})
  assert.equal(calls[0].headers.Cookie,'session=mock; share_999=A1c2')
  assert.equal(new URL(calls[0].url).origin,'https://cloud.189.cn')
  for(const bad of [{method:'GET'},{body:'type=MOVE&shareId=999'},{path:'/api/open/batch/checkBatchTask.action'},
    {tianyiCookie:'share_990=abcd'},{tianyiCookie:'share_999=xyz;session=other'}]){
    await assert.rejects(port.send({...call,...bad,headers:{}}))
  }
  assert.equal(calls.length,1)
})

test('Feijipan keeps file and folder ids separate and never uses the upload or download path',async()=>{
  const r=driveFixture(RecordDisk,'feijipan',[{code:200}])
  const req={...input('feijipan'),shareId:'AbcD'}
  assert.deepEqual(await r.drive.restore(req,'d:34'),[])
  assert.equal(r.calls[0].url.pathname,'/app/file/transfer')
  assert.deepEqual(r.calls[0].payload,{shareId:'AbcD',code:'A1c2',folderId:'34',targetFileId:'12',targetFolderId:'33'})
  await assert.rejects(r.drive.restore(req,'f:34'))
  await assert.rejects(r.drive.restore({...req,items:[{...a,id:'1,2'}]},'0'))
  assert.equal(r.calls.length,1)
  const bad=driveFixture(RecordDisk,'feijipan',[{code:200,failedCount:1}])
  await assert.rejects(bad.drive.restore(req,'0'))
  const other=driveFixture(RecordDisk,'ilanzou',[])
  await assert.rejects(other.drive.restore(req,'0'))
  assert.equal(other.calls.length,0)
})

function fastFixture(change={}) {
  const bundle={name:'package',id:'aliyun-fast-transfer:a1B2',folder:false,downloadBlocked:true,download:'',bytes:0}
  const destination={...target,id:'48:root',space:true}
  const request={...input('aliyun',[bundle]),code:'',shareId:'a1B2',aliyunFast:true,...change}
  const source={prepareRestore:async()=>request}
  const state={writes:0,result:['48:foo','48:bar'],active:true,after:[],before:[]}
  const drive={
    async list(id){assert.equal(id,destination.id);return state.writes?state.after.shift()??[]:state.before},
    async restore(pkg,id){
      assert.equal(id,destination.id)
      assert.equal(pkg,request)
      state.writes++
      state.afterSubmit?.()
      return state.result
    }
  }
  state.task=new ShareRestore()
  state.run=(rows=[bundle],path=[])=>state.task.run('aliyun',source,drive,rows,path,destination.id,destination,()=>state.active)
  return state
}

test('fast transfer resolves a single package to all new IDs in the chosen Aliyun space, including delayed results',async()=>{
  const s=fastFixture()
  const file={...a,id:'48:foo'}, folder={...b,id:'48:bar'}
  s.before=[{...a,id:'48:old',name:'package'}]
  const confirmed=[...s.before,folder,file]
  s.after=[[file],confirmed]
  await s.run()
  assert.equal(s.writes,1)
  assert.equal(s.task.confirmedRows,confirmed)
  await assert.rejects(s.run(),/重新/)
  assert.equal(s.writes,1)
})

test('an incomplete, stale, cross-space, replayed or ambiguous package result is never accepted',async()=>{
  const first={...a,id:'48:foo'},second={...b,id:'48:bar'}
  for(const id of ['partial','duplicated','existing','switched','empty','root','wrong','twice','mixed']){
    const s=fastFixture()
    s.after=[[first,second]]
    if(id==='partial')s.after=[[first]]
    if(id==='duplicated')s.result=['48:foo','48:foo']
    if(id==='existing')s.before=[first]
    if(id==='switched')s.afterSubmit=()=>s.active=false
    if(id==='empty')s.result=[]
    if(id==='root')s.result=['48:root']
    if(id==='wrong')s.result=['99:foo']
    if(id==='twice')s.after=[[first,second,first]]
    if(id==='mixed')s.after=[[first,{...second,spaceId:'88:root'}]]
    await assert.rejects(s.run(),/未确认/,id)
    assert.equal(s.task.confirmedRows,undefined)
    assert.equal(s.writes,1)
  }
})

test('package selection is not interchangeable with a folder, a preview item or a normal share',async()=>{
  for(const delta of [{aliyunFast:false},{code:'abc'},{token:'ordinary'},{shareId:'other'},{parent:'p'},{ancestors:['d']}]){
    const s=fastFixture(delta)
    await assert.rejects(s.run(),/重新/)
    assert.equal(s.writes,0)
  }
  const s=fastFixture()
  await assert.rejects(s.run(undefined,[b]),/重新/)
  assert.equal(s.writes,0)
})

function groupedSave(){
  const state={entries:[],reads:0,writes:[],opened:0,active:true}
  const groups=['one','two','three'].map((id,i)=>({path:[{id,folder:true}],
    files:[{...a,id:'reused',name:'file'+i}]}))
  const source=()=>{
    const index=state.opened++
    return {async prepareRestore(items,path) {
      assert.equal(path[0].id,groups[index].path[0].id)
      if(state.block===index) throw Error('已变化')
      return {...input('quark',items),parent:path[0].id}
    }}
  }
  const owner={
    async list(){state.reads++;return state.entries.slice()},
    async restore(request,parent){
      assert.equal(parent,target.id)
      state.writes.push([request.parent,request.items.map(item=>item.name)])
      if(state.reject===request.parent) throw Error('lost response')
      const id='new'+state.writes.length
      state.entries.push({...request.items[0],id})
      return [id]
    }
  }
  state.task=new ShareRestore()
  state.groups=groups
  state.run=()=>state.task.runGroups('quark',source,owner,groups,target.id,target,()=>state.active)
  return state
}

test('a cross-directory save confirms each group in a fresh source context before proceeding',async()=>{
  const s=groupedSave()
  await s.run()
  assert.equal(s.opened,3)
  assert.deepEqual(s.writes,[['one',['file0']],['two',['file1']],['three',['file2']]])
  assert.equal(s.task.report(3),'已转存 3 项')
  await assert.rejects(s.run())
  assert.equal(s.writes.length,3)
})

test('conflicting last-group names and forbidden paths fail before any search result is saved',async()=>{
  const s=groupedSave()
  s.entries=[{...a,name:'File2'}]
  await assert.rejects(s.run(),/同名/)
  assert.equal(s.opened+s.writes.length,0)
  const other=groupedSave()
  other.groups[2].files[0].name='file0'
  await assert.rejects(other.run(),/重名/)
  assert.equal(other.reads+other.writes.length,0)
  const folder=groupedSave()
  folder.groups[1].path[0].restoreBlocked=true
  assert.throws(()=>restoreFiles(folder.groups),/不允许/)
  assert.throws(()=>restoreFiles(Array.from({length:101},(_,i)=>({path:[],files:[{...a,name:String(i)}]}))),/100/)
})

test('a missing receipt stops all later writes and never reports an unsubmitted group as uncertain',async()=>{
  for(const fail of ['prepare','write']){
    const s=groupedSave()
    if(fail==='prepare') s.block=1
    else s.reject='two'
    await assert.rejects(s.run())
    assert.ok(s.task.submitted)
    assert.equal(s.opened,2)
    assert.equal(s.writes.length,fail==='prepare'?1:2)
    assert.equal(s.task.report(3),fail==='prepare'?'已转存 1 项，2 项未提交':'已转存 1 项，1 项待核对，1 项未提交')
    await assert.rejects(s.run())
    assert.equal(s.opened,2)
  }
})
