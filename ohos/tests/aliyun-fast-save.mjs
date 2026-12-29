// A synthetic account only. The browser's anonymous preview never supplies
// item IDs, credentials or a subset for this whole-package operation.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

const share='QuickTransfer123'
const grant='/adrive/v1/share/getShareToken',save='/adrive/v1/share/saveFile',watch='/v2/async_task/get'
const owner={user_id:'fixture-owner',resource_drive_id:'resource',backup_drive_id:'backup'}
const device={result:true}
const token={share_token:'ephemeral.fast-grant',share_id:share}
const target='backup:chosen'
const bundle={id:'aliyun-fast-transfer:'+share,name:'课件.zip 等文件',folder:false,download:'',bytes:0,downloadBlocked:true}
const request=(patch={})=>({platform:'aliyun',shareId:share,items:[{...bundle}],aliyunFast:true,
  code:'',token:'',ancestors:[],parent:'',...patch})
const item=(id,body={},status=201)=>({id,status,body})
const receipt=(...items)=>({to_drive_id:'backup',to_parent_file_id:'chosen',items})
const first=item('reply1',{file_id:'copy1'})
const second=item('reply2',{file_id:'copy2',async_task_id:'task2'})
const third=item('reply3',{async_task_id:'task3'})
const ok=receipt(first)
const login={platform:'aliyun',cookie:false,access:'fixture-account',device:'fixture-device',
  client:'web',subject:owner.user_id}
function fixture(responses=[],change={}) {
  const account={...login,...change}
  const state={calls:[],responses,active:true}
  const AccountStore={valid:record=>record===account&&state.active,confirm:async record=>AccountStore.valid(record)}
  const rcp={Request:class {
    constructor(url,method,headers,body) {
      this.url=new URL(url)
      this.method=method
      this.headers={...headers}
      this.body=JSON.parse(body)
    }
  },createSession(settings) {
    assert.equal(settings.requestConfiguration.transfer.autoRedirect,false)
    return {close(){},cancel(){},async fetch(call) {
      state.calls.push(call)
      const reply=state.responses.shift()
      assert.ok(reply,'unexpected remote operation')
      if(reply instanceof Error)throw reply
      const data=typeof reply==='function'?reply(state):reply
      return {statusCode:data.http??200,headers:{},toString:()=>JSON.stringify(data)}
    }}
  }}
  const {Aliyun,DriveTransport,ShareRestore}=loadDrive(['../core/Links.ts','Capabilities.ts','Restore.ts',
    'drives/Transport.ets','drives/Aliyun.ets'],['Aliyun','DriveTransport','ShareRestore'],
    {AccountStore,rcp,signDevice:async()=>({publicKey:'fixture-public',signature:'fixture-signature'})})
  state.drive=new Aliyun(account,new DriveTransport(account))
  state.task=new ShareRestore()
  state.paths=()=>state.calls.map(call=>call.url.pathname)
  state.run=(patch={},parent=target)=>state.drive.restore(request(patch),parent)
  return state
}

test('one confirmed package saves all returned IDs in order, with no preview IDs or bearer in the body',async()=>{
  const tx=fixture([owner,device,token,receipt(first,second,third),{state:'Running'},{state:'Succeed'},
    {async_task_id:'task3',state:'success',file_id:'copy3',drive_id:'backup',parent_file_id:'chosen'}])
  assert.deepEqual(await tx.run(),['backup:copy1','backup:copy2','backup:copy3'])
  assert.deepEqual(tx.paths(),['/v2/user/get','/users/v1/users/device/create_session',grant,save,watch,watch,watch])
  for(const call of tx.calls){
    const path=call.url.pathname
    assert.equal(call.method,'POST')
    assert.equal(call.url.origin,path==='/v2/user/get'?'https://user.aliyundrive.com':'https://api.aliyundrive.com')
    assert.equal(call.url.search,'')
    assert.equal(call.headers.Authorization,'Bearer '+login.access)
    assert.equal(call.headers['X-Device-Id'],login.device)
    assert.equal(call.headers['X-Share-Token'],path===save?token.share_token:undefined)
    assert.equal(call.headers.Cookie,undefined)
    if(path===save||path===grant){
      assert.equal(call.headers['X-Signature'],'fixture-signature')
      assert.equal(call.headers['X-Canary'],'client=web,app=adrive,version=v0.0.1')
    }
    assert.doesNotMatch(JSON.stringify(call.body),/ephemeral|fixture-account|aliyun-fast-transfer|课件/)
  }
  assert.deepEqual(tx.calls[2].body,{share_id:share})
  assert.deepEqual(tx.calls[3].body,{share_id:share,to_drive_id:'backup',to_parent_file_id:'chosen'})
  assert.deepEqual(tx.calls.slice(4).map(c=>c.body),['task2','task2','task3'].map(async_task_id=>({async_task_id})))
})

test('the save route accepts the exact public bundle only, never an ordinary share or preview selection',async()=>{
  const tx=fixture()
  for(const patch of [{platform:'quark'},{shareId:''},{shareId:'fast-id'},{shareId:'../bad'},
    {aliyunFast:false},{code:'1234'},{token:'from-share'},{parent:'root'},{ancestors:['folder']},
    {items:[]},{items:[bundle,bundle]},{details:[{id:'preview'}]},{destinationId:'other'}]){
    await assert.rejects(tx.run(patch))
  }
  for(const patch of [{id:'preview'},{id:'aliyun-fast-transfer:Other'},{folder:true},{name:'../other'},
    {bytes:3},{space:true},{spaceId:'backup:root'},{grant:'injected'},{downloadBlocked:false},
    {download:'https://example.org/preview'},{readOnly:true},{restoreBlocked:true}]){
    await assert.rejects(tx.run({items:[{...bundle,...patch}]}))
  }
  assert.deepEqual(tx.paths(),[])
  for(const change of [{platform:'xunlei'},{access:''},{cookie:true},{device:''}]){
    const bad=fixture([],change)
    await assert.rejects(bad.run())
    assert.deepEqual(bad.paths(),[])
  }
})

test('a switched, closed, foreign, ambiguous or read-only destination gets no write',async()=>{
  for(const parent of ['0','@spaces','backup:..','backup:other:folder','unknown:chosen','album:root']){
    const tx=fixture([owner,device,{data:{driveId:'album',userId:owner.user_id,canWrite:false}}])
    await assert.rejects(tx.run({},parent))
    assert.ok(!tx.paths().includes(grant)&&!tx.paths().includes(save))
  }
  const wrong=fixture([{...owner,user_id:'another'}])
  await assert.rejects(wrong.run(),/账号已变更/)
  for(const action of [state=>{state.active=false},state=>state.drive.close()]){
    const tx=fixture([owner,device,state=>{action(state);return token}])
    await assert.rejects(tx.run())
    assert.ok(!tx.paths().includes(save))
  }
  const switched=fixture([owner,device,token,state=>{state.active=false;return ok}])
  await assert.rejects(switched.run(),/已变更/)
  assert.equal(switched.paths().filter(p=>p===save).length,1)
})

test('simultaneous attempts on one adapter cannot write the package twice',async()=>{
  const tx=fixture([owner,device,token,ok])
  const results=await Promise.allSettled([tx.run(),tx.run()])
  assert.equal(results.filter(r=>r.status==='fulfilled').length,1)
  assert.equal(tx.paths().filter(p=>p===grant).length,1)
  assert.equal(tx.paths().filter(p=>p===save).length,1)
})

test('readback checks both the chosen space and the actual parent, not just a matching file ID',async()=>{
  const file={file_id:'copy1',name:'saved.zip',drive_id:'backup',size:3,type:'file'}
  const source={prepareRestore:async()=>request()}
  for(const parent of ['other','chosen',undefined]){
    const after={items:[{...file,parent_file_id:parent}]}
    const tx=fixture([owner,device,{items:[]},token,ok,after])
    const run=tx.task.run('aliyun',source,tx.drive,[bundle],[],target,{id:target,folder:true},()=>tx.active)
    if(parent==='other'){
      await assert.rejects(run)
      assert.equal(tx.task.confirmedRows,undefined)
    }else{
      await run
      assert.deepEqual(tx.task.confirmedRows.map(r=>r.id),['backup:copy1'])
    }
    assert.equal(tx.paths().filter(path=>path===save).length,1)
  }
})

test('only an unambiguous, fresh share token is used on saveFile',async()=>{
  for(const invalid of [{},{share_token:''},{share_token:'\r\nInjected: x'},{share_token:login.access},
    {share_token:123},{...token,share_id:'other'},{...token,success:false},{...token,error:'denied'},
    {http:302},{http:500},new Error('lost token')]){
    const tx=fixture([owner,device,invalid,ok])
    await assert.rejects(tx.run())
    assert.equal(tx.calls.length,3)
    assert.ok(!tx.paths().includes(save))
  }
})

test('missing, partial, stale or conflicting acknowledgements never trigger a second saveFile',async()=>{
  const bad=[{},receipt(),receipt(4),receipt({id:'x',status:200}),receipt(item('',{file_id:'copy'})),
    receipt({...first,to_parent_file_id:'other'}),receipt({...first,share_id:'other'}),
    receipt(item('missing',{})),receipt(item('unknown',{file_id:'root'})),
    receipt(item('space',{file_id:'backup:other'})),receipt(item('no-status',{file_id:'ok'},null)),
    receipt(first,first),receipt(first,item('second',{file_id:'copy1'})),
    receipt(second,item('third',{async_task_id:'task2'})),
    {...ok,to_drive_id:'other'},{...ok,to_parent_file_id:'other'},{...ok,share_id:'wrong'},
    {...ok,failed_count:1},{...ok,success:false},{...ok,error_code:451},
    {http:302},{http:500},new Error('connection interrupted')]
  for(const patch of [{file_id:''},{async_task_id:'bad\nvalue'},{parent_file_id:'other'},{drive_id:'other'},
    {share_id:'wrong'},{code:'Forbidden'},{state:'failed'},{state:'pending'},{exist:true},{exist:'true'},
    {success:false},{failed_count:1}]){
    bad.push(receipt(item('item',{...first.body,...patch})))
  }
  for (const failed of bad) {
    const tx=fixture([owner,device,token,failed,ok])
    await assert.rejects(tx.run())
    assert.equal(tx.paths().filter(path=>path===save).length,1)
    assert.ok(!tx.paths().includes('/adrive/v4/batch'))
  }
  const quota=item('refused',{code:'QuotaExhausted.Drive',message:'not-for-display'},400)
  const partial=fixture([owner,device,token,receipt(first,quota)])
  await assert.rejects(partial.run(),/阿里快传已转存 1 项，另有 1 项未完成/)
  const failed=fixture([owner,device,token,receipt(quota)])
  await assert.rejects(failed.run(),/空间不足/)
})

test('a successful task requires an actual target ID and every task echo must match',async()=>{
  for(const result of [{state:'Succeed'},{state:'succeed',file_id:'f',async_task_id:'stale'},
    {state:'success',file_id:'f',drive_id:'other'},{state:'failed'},{state:'unknown'},{state:'pending'},
    new Error('lost task')]) {
    const tx=fixture([owner,device,token,receipt(third),...Array(45).fill(result)])
    await assert.rejects(tx.run())
    assert.equal(tx.paths().filter(p=>p===save).length,1)
    assert.ok(tx.calls.length>=5&&tx.calls.length<=44)
  }
  const moved=fixture([owner,device,token,receipt(second),{state:'Succeed',file_id:'different'}])
  await assert.rejects(moved.run())
  const stale=fixture([owner,device,token,receipt(third),{state:'Running',file_id:'old'},
    {state:'Succeed',file_id:'different'}])
  await assert.rejects(stale.run())
})

test('a 401 share failure is not an account expiration and no server text or token is displayed',async()=>{
  for(const [code,text] of [['ShareExpired','已过期'],['ShareNotFound','已取消'],['SharePunished','不可访问'],
    ['ShareMaxSaveUserCountExceed','人数已达上限'],['ShareNoValidFile','没有可保存'],
    ['ShareTokenExpired','凭据已失效'],['ShareTokenInvalid','凭据已失效'],['ShareTokenlnvalid','凭据已失效']]){
    const reply={http:401,code,message:'private-token'}
    for(const at of [[reply],[token,reply]]) {
      const tx=fixture([owner,device,...at])
      await assert.rejects(tx.run(),error=>error.message.includes(text)&&!/登录|private-token/.test(error.message))
      assert.equal(tx.calls.length,at.length+2)
    }
  }
  const expired=fixture([owner,device,{http:401,code:'AccessTokenExpired'}])
  await assert.rejects(expired.run(),/登录已过期/)
  const stale=fixture([owner,device,{code:'ShareExpired',message:'private-token'}])
  await assert.rejects(stale.run(),/快传链接已过期/)
})

test('transport exceptions cannot expose response fragments, URLs or tokens',async()=>{
  const interrupted=new Error('https://example.org/fixture-account?grant=ephemeral.fast-grant')
  for(const responses of [[interrupted],[owner,device,interrupted],[owner,device,token,interrupted],
    [owner,device,token,receipt(second),interrupted]]){
    const tx=fixture(responses)
    await assert.rejects(tx.run(),error=>!/example[.]org|fixture-account|ephemeral/.test(error.message))
    assert.ok(tx.paths().filter(path=>path===save).length<=1)
  }
})
