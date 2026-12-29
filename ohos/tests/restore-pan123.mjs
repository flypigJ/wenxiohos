// Offline mshare integration. The ordinary signed personal API must not receive these writes.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

const platform='pan123'
const driveItem={id:'42',name:'example.zip',bytes:4,folder:false,download:''}
const detail={id:'42',s3:'123456-0',etag:'0123456789abcdef0123456789abcdef',storage:'node'}
const request={platform,shareId:'share-key',parent:'0',ancestors:[],items:[driveItem],details:[detail],code:'1234',token:''}
const ok=data=>({code:0,data})
const begin=ok({taskID:'task-1'})
const done=ok({status:2,newFileId:43})
function fixture(replies,opts={}){
  const state={active:true,calls:[],cancelled:0,closed:0}
  const login={platform,access:'fake-personal',cookie:false,...opts.login}
  const AccountStore={active:()=>state.active?login:undefined,valid:x=>x===login&&state.active,
    confirm:async x=>x===login&&state.active&&!opts.deny,legacy:()=>false}
  const rcp={
    Request:class {constructor(address,method,headers,body){Object.assign(this,{url:new URL(address),method,headers,body})}},
    createSession:config=>({async fetch(req){
      const index=state.calls.length
      state.calls.push({config,...req})
      let response=replies[index]
      if(typeof response==='function')response=response(state)
      if(response instanceof Error)throw response
      if(response===undefined)throw new Error('unexpected request')
      req.destination(new TextEncoder().encode(JSON.stringify(response)).buffer)
      return {headers:{},statusCode:opts.status||200}
    },cancel(){state.cancelled++},close(){state.closed++}})
  }
  const {Pan123}=loadDrive(['drives/RestoreTransport.ets','drives/Pan123.ets'],['Pan123'],{rcp,AccountStore})
  state.drive=new Pan123(login,{send(){throw new Error('wrong host')},close(){}})
  state.restore=(value=request,target='7')=>state.drive.restore(value,target)
  return state
}

test('123 waits for each official node and returns ordered destination IDs without mutating the selection',async()=>{
  const second={...driveItem,id:'53',folder:true,name:'books',bytes:0}
  const selection={...request,items:[driveItem,second],details:[{id:'53',s3:'node2-1'},detail]}
  const before=JSON.stringify(selection)
  const s=fixture([begin,ok({status:1}),done,ok({taskID:'task-2'}),ok({state:'done'})])
  assert.deepEqual(await s.restore(selection),['43',''])
  assert.equal(JSON.stringify(selection),before)
  assert.deepEqual(s.calls.map(r=>r.method),['POST','GET','GET','POST','GET'])
  assert.equal(s.closed,s.calls.length)
  for(const [i,r] of s.calls.entries()){
    assert.equal(r.url.origin,'https://'+(i<3?'123456':'node2')+'.mshare.123pan.cn')
    assert.equal(r.url.pathname,'/b/api/restful/goapi/v1/file/copy/save'+(r.method==='GET'?'/get':''))
    assert.equal(r.headers.Authorization,'Bearer fake-personal')
    assert.equal(r.headers.platform,'web')
    assert.match(r.headers.LoginUuid,/^[a-f0-9]{32}$/)
    assert.equal(r.headers.LoginUuid,s.calls[0].headers.LoginUuid)
    assert.equal(r.config.requestConfiguration.transfer.autoRedirect,false)
    assert.equal(r.headers.Cookie,undefined)
    assert.equal(r.headers['auth-key'],undefined)
    if(r.method==='GET')assert.equal(r.url.searchParams.get('taskID'),i<3?'task-1':'task-2')
  }
  const payload=JSON.parse(s.calls[0].body)
  assert.equal(payload.shareKey,request.shareId)
  assert.equal(payload.sharePwd,'1234')
  assert.equal(payload.superAdmin,null)
  assert.deepEqual(payload.fileList,[{fileID:42,fileId:42,size:4,etag:detail.etag,type:0,
    parentFileID:7,parentFileId:7,fileName:driveItem.name,driveID:0,driveId:0,
    s3keyFlag:detail.s3,S3KeyFlag:detail.s3,StorageNode:'node'}])
  assert.equal(JSON.parse(s.calls[3].body).fileList[0].type,1)
})

test('123 validates every item before a write and never accepts a foreign host, share or family directory',async()=>{
  const other={...driveItem,id:'43',name:'second'}
  for(const invalid of [{shareId:''},{shareId:'a/../../other'},{platform:'c139'},{items:[]},
    {items:[{...driveItem,readOnly:true}]},{items:[{...driveItem,restoreBlocked:true}]},{items:[{...driveItem,id:'9007199254740993'}]},
    {details:[]},{details:[{...detail,id:'43'}]},
    ...['.evil','other/path','evil@host','bad.example-0','abc?node','-123',''].map(s3=>(
      {items:[driveItem,other],details:[detail,{id:'43',s3}]}))]){
    const s=fixture([begin,done])
    await assert.rejects(s.restore({...request,...invalid}))
    assert.equal(s.calls.length,0)
  }
  for(const target of ['@family:123','-1','../x','9007199254740993']){
    const s=fixture([begin,done])
    await assert.rejects(s.restore(request,target))
    assert.equal(s.calls.length,0)
  }
})

test('123 treats lost, denied and ambiguous submissions as unconfirmed, never sends a second POST',async()=>{
  for(const [replies,opts] of [
    [[begin],{status:307}],[[begin],{status:403}],[[begin],{status:429}],[[new Error('network')]],
    [[ok({})]],[[ok({taskID:'0'})]],[[ok({taskID:'bad&shareId=x'})]],[[{code:20101,data:{taskID:'x'}}]],
    [[begin,ok({status:2,state:'failed',finished:true})]],[[begin,ok({status:2,error_code:1})]],
    [[begin,ok({status:2,taskID:'different'})]],[[begin,ok({status:2,parentFileID:8})]],
    [[begin,ok({status:2,newFileId:0})]],[[begin,ok({status:2,newFileId:7,fileId:'8'})]],
    [[begin,state=>{state.drive.close();return done}]],[[state=>{state.active=false;return begin}]]
  ]){
    const s=fixture(replies,opts)
    await assert.rejects(s.restore())
    assert.equal(s.calls.filter(r=>r.method==='POST').length,1)
    assert.ok(s.calls.length<=2)
  }
  const waiting=fixture([begin,...Array(15).fill(ok({status:1,newFileId:43}))])
  await assert.rejects(waiting.restore(),/超时/)
  assert.equal(waiting.calls.length,16)
  for(const opts of [{deny:true},{login:{cookie:true}},{login:{platform:'c139'}}]){
    const s=fixture([],opts)
    await assert.rejects(s.restore())
    assert.equal(s.calls.length,0)
  }
})
