// Synthetic personal-drive listings and transaction receipts only.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {driveFixture,loadDrive} from './support/drive.mjs'

const bytes=Buffer.from('abc')
const digest=createHash('md5').update(bytes).digest('hex')
const other=createHash('md5').update('other').digest('hex')
const source={name:'sample.bin',size:bytes.length,md5:digest}
const drivers=['drives/Guangya.ts','drives/Pan123.ets']
const {Guangya,Pan123}=loadDrive(drivers,['Guangya','Pan123'])
const {UploadSession}=loadDrive(['uploads/UploadSession.ets'],['UploadSession'])

test('personal folders expose only explicit, consistent whole-file content hashes',async()=>{
  const aliases=[
    {md5:digest.toUpperCase()},
    {contentHashAlgorithm:'MD-5',contentHash:digest},
    {content_hash_name:'md5',content_hash:digest.toUpperCase()},
    {resType:2,md5:digest},
    {md5:digest+'-2'},
    {contentHash:digest},
    {contentHashAlgorithm:'sha1',contentHash:digest},
    {contentHashAlgorithm:'md5',content_hash_name:'sha1',contentHash:digest},
    {md5:digest,contentHashAlgorithm:'md5',contentHash:other},
    {fileSize:0,md5:digest}
  ]
  const list=aliases.map((row,i)=>({fileId:'a'+i,fileName:'a'+i,fileSize:3,resType:1,...row}))
  const duck=driveFixture(Guangya,'guangya',[{code:0,data:{list}}])
  const results=await duck.drive.list('12')
  const misplaced={...list[0],md5:digest,parentId:'other'}
  await assert.rejects(driveFixture(Guangya,'guangya',[{code:0,data:{list:[misplaced]}}]).drive.list('12'),/目录/)
  assert.deepEqual(results.map(f=>f.md5),aliases.map((_,i)=>i<3?digest:undefined))
  const rows=[{Etag:digest.toUpperCase()},{Type:1,Etag:digest},{Etag:digest+'-2'},{Etag:'"'+digest+'"'},
    {md5:digest},{Etag:digest,Size:0},{Etag:digest,Type:2}]
  const InfoList=rows.map((row,i)=>({Type:0,Size:3,FileId:100+i,FileName:'f'+i,...row}))
  const pan=driveFixture(Pan123,'pan123',[{code:0,data:{InfoList}}])
  assert.deepEqual((await pan.drive.list('0')).map(f=>f.md5),rows.map((_,i)=>i===0?digest:undefined))
})

for(const platform of ['guangya','pan123'])test(platform+' rejects a conflicting personal directory during rapid confirmation',async()=>{
  const duck=platform==='guangya'
  const known=duck?{fileId:'42',fileName:source.name,fileSize:3,resType:1,parentId:'12',md5:digest}:
    {FileId:42,FileName:source.name,Size:3,Type:0,ParentFileId:12,Etag:digest}
  const check=async(patch,parent='12')=>{
    const row={...known,...patch}
    const reply={code:0,data:duck?{list:[row]}:{InfoList:[row]}}
    const {drive}=driveFixture(duck?Guangya:Pan123,platform,Array(4).fill(reply))
    const state=Object.assign(Object.create(UploadSession.prototype),{platform,parent,drive,
      current:()=>true,checkAccount:async()=>{}})
    state.submitted=true
    try { await state.confirmRapid(source,'42') } finally { assert.equal(state.submitted,true) }
  }
  await check({})
  await check(duck?{parentId:''}:{ParentFileId:0},'0')
  await check(duck?{parentId:12,contentHashAlgorithm:'MD5',contentHash:digest.toUpperCase()}:
    {ParentFileId:'12',FileId:'42',Etag:digest.toUpperCase()})
  const invalid=duck?[
    {parentId:13},{parentId:null},{parentId:{id:12}},{parentId:''},{parent_id:'13'},{parentFileId:13},
    {resType:2},{res_type:2},{isDir:true},{resType:[]},{fileId:'wrong'},{file_id:'other'},{id:'other'},
    {fileSize:4},{file_size:4},{md5:other},{md5:[digest]},{MD5:other},
    {contentHashAlgorithm:'md5',contentHash:other},{contentHashAlgorithm:'md5',contentHash:digest,content_hash:other}
  ]:[
    {ParentFileId:13},{ParentFileId:null},{ParentFileId:{id:12}},{ParentFileId:''},{parent_id:'13'},{parentFileId:13},
    {Type:1},{Type:false},{type:1},{FileId:'999'},{file_id:'13'},{fileId:'13'},{Size:4},{size:4},
    {Etag:other},{Etag:[digest]},{Etag:digest+'-1'},{md5:other},{ETag:other},{etag:other}
  ]
  for(const patch of invalid) await assert.rejects(check(patch),/receipt|pending|list/,JSON.stringify(patch))
})

const start={code:156,data:{taskId:'task'}}
const complete={code:0,data:{fileId:'saved',taskId:'task',parentId:'',fileName:source.name,fileSize:3,md5:digest}}
const info={FileId:42,Type:0,FileName:source.name,Size:3,Etag:digest,ParentFileId:12}
const panData=data=>({code:0,data})
const panHit=panData({Reuse:true,Info:info})
function fixture(platform,replies,parent=platform==='guangya'?'0':'12') {
  const login={platform,cookie:false,client:'web',access:'fixture',device:'fixture-device'}
  const calls=[]
  const state={platform,parent,submitted:false,ready:true,checks:0,
    check(){if(!this.ready)throw Error('account')},
    async checkAccount(){this.check();this.checks++}}
  class DriveTransport {
    async send(call) {
      assert.equal(state.submitted,true)
      assert.equal(call.method,'POST')
      assert.equal(call.headers.Authorization||call.headers.authorization,'Bearer fixture')
      assert.equal(call.headers.Cookie,undefined)
      calls.push({path:call.path,body:JSON.parse(call.body)})
      const item=replies.shift()
      assert.ok(item,'unexpected API call')
      if(item instanceof Error) throw item
      return typeof item==='function'?item(state):structuredClone(item)
    }
  }
  const names=platform==='guangya'?['DriveUpload']:['Pan123','rapidPan123']
  const api=loadDrive([...drivers,'uploads/UploadFile.ets','uploads/UploadSession.ets',
    'uploads/DriveUpload.ets','uploads/TokenUpload.ets'],names,{DriveTransport})
  const fail=()=>assert.fail('a digest probe must never upload bytes')
  let probe
  if(platform==='guangya'){
    const uploader=new api.DriveUpload(login,parent,fail)
    probe=file=>uploader.rapid(file,state)
  }else{
    state.pan=new api.Pan123(login,new DriveTransport())
    state.putPart=fail
    probe=file=>api.rapidPan123(state,file)
  }
  return {state,calls,run:(file=source)=>probe(file)}
}

test('Guangya reuses only code 156, polls the exact task and never requests the object store',async()=>{
  const pending=[145,146,147,155,163].map(code=>({code,data:{taskId:'task'}}))
  const tx=fixture('guangya',[start,...pending,complete])
  assert.equal(await tx.run(),'saved')
  assert.equal(tx.state.submitted,true)
  assert.equal(tx.state.checks,7)
  assert.deepEqual(tx.calls[0],{path:'/nd.bizuserres.s/v1/get_res_center_token',
    body:{capacity:2,name:source.name,parentId:'',res:{fileSize:3,md5:digest}}})
  assert.equal(tx.calls.length,7)
  for(const call of tx.calls.slice(1))assert.deepEqual(call,{
    path:'/nd.bizuserres.s/v1/file/get_info_by_task_id',body:{taskId:'task'}})
  const miss=fixture('guangya',[{code:0,data:{taskId:'upload-only'}}],'folder')
  assert.equal(await miss.run(),undefined)
  assert.equal(miss.state.submitted,false)
  assert.equal(miss.calls.length,1)
  assert.equal(miss.calls[0].body.parentId,'folder')
})

test('123 personal probes honor explicit Reuse and do not ask for object URLs even when miss includes an ID',async()=>{
  for(const reuse of [true,false]){
    const tx=fixture('pan123',[panData({Reuse:reuse,Info:info})])
    assert.equal(await tx.run(),reuse?'42':undefined)
    assert.equal(tx.state.submitted,reuse)
    assert.deepEqual(tx.calls,[{path:'/b/api/file/upload_request',body:{driveId:0,duplicate:1,etag:digest,
      fileName:source.name,parentFileId:12,size:3,type:0}}])
  }
  const minimal=fixture('pan123',[panData({Reuse:'0'})])
  assert.equal(await minimal.run(),undefined)
  assert.equal(minimal.state.submitted,false)
  const long='9223372036854775810'
  const direct=fixture('pan123',[panData({Reuse:1,FileId:long,Etag:digest.toUpperCase()})])
  assert.equal(await direct.run(),long)
})

test('Guangya contradictory, missing or lost receipts never become a retryable miss',async()=>{
  const invalid=[
    [new Error('network')],[{data:{taskId:'task'}}],[{code:0,data:{}}],
    [{code:0,data:{taskId:'task',instant:true}}],[{code:0,data:{taskId:'task',fileId:'saved'}}],
    [{code:0,data:{taskId:'task',file_id:'saved'}}],[{code:0,taskId:'task',data:null}],
    [{code:0,errorCode:401,data:{taskId:'task'}}],[{code:156,data:{taskId:'task',success:false}}],
    [{code:156,data:{taskId:'task',parentId:'other'}}],[{code:156,data:{taskId:'task',md5:other}}],
    [{code:156,data:{taskId:'task',res:{fileSize:8}}}],[{code:156,data:{}}],
    [start,new Error('lost poll')],[start,{code:0,data:{...complete.data,taskId:'other'}}],
    [start,{code:0,data:{...complete.data,md5:other}}],[start,{code:0,data:{...complete.data,fileSize:9}}],
    [start,{code:0,data:{...complete.data,fileName:'changed'}}],
    [start,{code:0,data:{...complete.data,resType:2}}],[start,{code:0,data:{...complete.data,fileId:'0'}}],
    [start,{code:0,data:{...complete.data,status:'failed'}}],
    [start,{code:145,data:{fileId:'premature'}},complete],
    [start,...Array(30).fill({code:147})]
  ]
  for(const failure of invalid) {
    const tx=fixture('guangya',[...failure])
    await assert.rejects(tx.run())
    assert.equal(tx.state.submitted,true)
    const count=tx.calls.length
    assert.ok(count<=failure.length)
    assert.equal(tx.calls.filter(c=>c.path.endsWith('get_res_center_token')).length,1)
    await assert.rejects(tx.run())
    assert.equal(tx.calls.length,count)
  }
})

test('123 missing flags, business failures and mismatched receipts keep the submitted lock',async()=>{
  const invalid=[new Error('network'),{code:401},{code:0,errorCode:401,data:{Reuse:false}},
    {code:0,resultCode:400,data:{Reuse:false}},
    {code:0,success:'false',data:{Reuse:true,Info:info}},panData({}),panData({Reuse:null}),
    panData({Reuse:'unknown'}),panData({Reuse:false,Info:{success:false}}),
    panData({Reuse:false,Info:{...info,Reuse:true}}),panData({Reuse:false,FileId:2,Info:info}),
    panData({Reuse:true,Info:info,FileId:44}),panData({Reuse:true,Info:info,ParentFileId:13}),
    panData({Reuse:true,Info:info,Etag:other}),panData({Reuse:true,Info:info,Size:300}),
    panData({Reuse:true,Info:info,status:'failed'}),panData({Reuse:true}),panData({Reuse:true,Info:[]})]
  for(const patch of [{FileId:0},{Type:1},{FileName:'renamed'},{Size:2},{Etag:other},{ParentFileId:55}]){
    invalid.push(panData({Reuse:true,Info:{...info,...patch}}))
  }
  for(const response of invalid){
    const tx=fixture('pan123',[response])
    await assert.rejects(tx.run())
    assert.equal(tx.state.submitted,true)
    await assert.rejects(tx.run())
    assert.equal(tx.calls.length,1)
  }
})

test('a miss cannot unlock fallback when an alias contradicts the same parent, file, size or checksum',async()=>{
  for (const patch of [{parentId:null},{parent_id:'other'},{file_id:'saved'},{file_size:4},
    {md5:other},{MD5:other},{res:{contentHashAlgorithm:'MD5',contentHash:other}},{res_type:2}]){
    const tx=fixture('guangya',[{code:0,data:{taskId:'task',...patch}}])
    await assert.rejects(tx.run(),/receipt/,JSON.stringify(patch))
    assert.equal(tx.state.submitted,true)
    assert.equal(tx.calls.length,1)
  }
  for (const patch of [{parent_id:13},{parentFileId:'13'},{file_id:43},{fileId:43},{size:4},
    {md5:other},{etag:other},{ETag:other},{type:1}]){
    const tx=fixture('pan123',[panData({Reuse:false,Info:{...info,...patch}})])
    await assert.rejects(tx.run(),/receipt/,JSON.stringify(patch))
    assert.equal(tx.state.submitted,true)
    assert.equal(tx.calls.length,1)
  }
  const duck=fixture('guangya',[{code:0,data:{taskId:'task',parent_id:'',res:{md5:digest.toUpperCase()}}}])
  assert.equal(await duck.run(),undefined)
  const pan=fixture('pan123',[panData({Reuse:false,Info:{...info,Etag:'',file_id:'42',parent_id:'12'}})])
  assert.equal(await pan.run(),undefined)
})

for(const platform of ['guangya','pan123'])test(platform+' guards the selected source, account and cancellation',async()=>{
  for(const patch of [{name:'../invalid'},{size:0},{size:0.2},{size:Number.MAX_SAFE_INTEGER+1},
    {md5:''},{md5:digest+'-1'},{md5:'not-a-content-hash'}]){
    const tx=fixture(platform,[])
    await assert.rejects(tx.run({...source,...patch}))
    assert.equal(tx.calls.length,0)
    assert.equal(tx.state.submitted,false)
  }
  const switched=fixture(platform,[])
  switched.state.ready=false
  await assert.rejects(switched.run(),/account/)
  assert.equal(switched.calls.length,0)
  assert.equal(switched.state.submitted,false)
  const lost=fixture(platform,[state=>{state.ready=false;return platform==='guangya'?start:panHit}])
  await assert.rejects(lost.run(),/account/)
  assert.equal(lost.calls.length,1)
  assert.equal(lost.state.submitted,true)
  const concurrent=fixture(platform,platform==='guangya'?[start,complete]:[panHit])
  const results=await Promise.allSettled([concurrent.run(),concurrent.run()])
  assert.equal(results.filter(r=>r.status==='fulfilled').length,1)
  assert.equal(concurrent.calls.length,platform==='guangya'?2:1)
})
