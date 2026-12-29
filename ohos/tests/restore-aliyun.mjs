// Synthetic Aliyun account and share data. Only the normal /s share route.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {loadDrive} from './support/drive.mjs'

const share='Share17'
const dest='backup:chosen'
const token='short-lived.opaque-grant'
const batch='/adrive/v4/batch'
const task='/v2/async_task/get'
const owner={user_id:'user',resource_drive_id:'resource',backup_drive_id:'backup'}
const file=(id,folder=false)=>({id,folder,name:id+(folder?'':'.txt'),bytes:folder?0:42,download:''})
const req=(patch={})=>({platform:'aliyun',shareId:share,token,code:'ABcd',ancestors:[],parent:'',
  items:[file('source')],...patch})
const outcome=(body,id='0',status=200)=>({id,status,body})
const saved={file_id:'copy',drive_id:'backup',parent_file_id:'chosen'}
const ok={responses:[outcome(saved)]}
function fixture(responses=[], login={}) {
  const state={calls:[],responses,active:true}
  const account={platform:'aliyun',cookie:false,access:'fixture-access',device:'own-device',
    client:'web',subject:'user',...login}
  const AccountStore={valid:current=>current===account&&state.active,confirm:async current=>AccountStore.valid(current)}
  const rcp={
    Request:class {
      constructor(url,method,headers,body){
        this.url=new URL(url);this.method=method;this.headers={...headers};this.body=JSON.parse(body)
      }
    },
    createSession(settings) {
      assert.equal(settings.requestConfiguration.transfer.autoRedirect,false)
      return {cancel(){},close(){},async fetch(request){
        state.calls.push(request)
        const reply=state.responses.shift()
        assert.ok(reply,'unexpected request')
        const result=typeof reply==='function'?await reply(request,state):reply
        return {statusCode:result.http??200,headers:{},toString:()=>JSON.stringify(result)}
      }}
    }
  }
  const {Aliyun,DriveTransport}=loadDrive(['drives/Transport.ets','drives/Aliyun.ets'],['Aliyun','DriveTransport'],
    {AccountStore,rcp,signDevice:async()=>({publicKey:'test-key',signature:'test-signature'})})
  state.drive=new Aliyun(account,new DriveTransport(account))
  return state
}

test('Aliyun sends one scoped copy batch and polls only the returned task with account authorization',async()=>{
  const q=fixture([owner,{result:true},{responses:[
    outcome({async_task_id:'task1'},'1'),outcome(saved)
  ]},{state:'running'},{state:'succeed',async_task_id:'task1'}])
  const request=req({items:[file('source'),file('dir',true)]})
  assert.deepEqual(await q.drive.restore(request,dest),['backup:copy',''])
  assert.deepEqual(q.calls.map(r=>r.url.pathname),['/v2/user/get','/users/v1/users/device/create_session',batch,task,task])
  for(const r of q.calls){
    assert.equal(r.method,'POST')
    assert.equal(r.url.origin,r.url.pathname==='/v2/user/get'?'https://user.aliyundrive.com':'https://api.aliyundrive.com')
    assert.equal(r.headers.Authorization,'Bearer fixture-access')
    assert.equal(r.headers.Cookie,undefined)
    assert.equal(r.headers['X-Share-Token'],r.url.pathname===batch?token:undefined)
    assert.doesNotMatch(JSON.stringify(r.body),/fixture-access|ABcd|opaque-grant/)
  }
  const sent=q.calls[2]
  assert.equal(sent.headers['X-Signature'],'test-signature')
  assert.deepEqual(sent.body,{resource:'file',requests:['source','dir'].map((id,index)=>({
    id:String(index),method:'POST',url:'/file/copy',headers:{'Content-Type':'application/json'},
    body:{share_id:share,file_id:id,to_drive_id:'backup',to_parent_file_id:'chosen',auto_rename:true}
  }))})
  assert.deepEqual(q.calls.at(-1).body,{async_task_id:'task1'})
})

test('Aliyun rejects foreign, empty, invalid and fast-transfer sources before contacting the account',async()=>{
  for(const patch of [
    {platform:'quark'},{shareId:''},{shareId:'bad/id'},{token:''},{token:'x\r\nCookie: secret'},
    {items:[]},{items:[file('same'),file('same')]},{items:Array.from({length:101},(_,i)=>file('a'+i))},
    {items:[file('aliyun-fast-transfer:'+share)]},{items:[file('resource:personal')]},{items:[file('root',true)]},
    {items:[{...file('a'),space:true}]},{items:[{...file('a'),spaceId:'backup:root'}]},
    {items:[file('a')],ancestors:['a'],parent:'a'}
  ]){
    const q=fixture()
    await assert.rejects(q.drive.restore(req(patch),dest))
    assert.equal(q.calls.length,0)
  }
  for(const login of [{platform:'pikpak'},{access:''},{cookie:true}]) {
    const q=fixture([],login)
    await assert.rejects(q.drive.restore(req(),dest))
    assert.equal(q.calls.length,0)
  }
})

test('Aliyun never guesses a space, writes to a read-only album, or submits with a switched identity',async()=>{
  for (const target of ['0','@spaces','backup:../dir','other:folder','album:root']) {
    const q=fixture([owner,{result:true},{data:{driveId:'album',canWrite:false,userId:owner.user_id}}])
    await assert.rejects(q.drive.restore(req(),target))
    assert.ok(!q.calls.some(r=>r.url.pathname===batch))
  }
  const other=fixture([{...owner,user_id:'another'}])
  await assert.rejects(other.drive.restore(req(),dest),/账号已变更/)
  assert.equal(other.calls.length,1)
  const cancelled=fixture([owner,(request,q)=>{q.drive.close();return {result:true}}])
  await assert.rejects(cancelled.drive.restore(req(),dest))
  assert.ok(!cancelled.calls.some(r=>r.url.pathname===batch))
})

test('Aliyun rejects incomplete, conflicting and failed responses, never replaying a submitted write',async()=>{
  const errors=[{}, {responses:[]}, {responses:[outcome(saved,'1')]},
    {responses:[outcome(saved),outcome(saved)]}, {responses:[outcome(saved,'0',409)]},
    {responses:[outcome({...saved,success:false})]}, {responses:[outcome({})]},
    {responses:[outcome({...saved,code:'Forbidden'})]}, {responses:[outcome({...saved,drive_id:'other'})]},
    {responses:[outcome({...saved,parent_file_id:'other'})]}, {responses:[outcome({...saved,share_id:'other'})]},
    {responses:[outcome({...saved,source_file_id:'other'})]}, {responses:[outcome({...saved,exist:true})]},
    {http:302},{http:401},{http:503},()=>{throw new Error('response lost')}]
  for (const failure of errors) {
    const q=fixture([owner,{result:true},failure,ok])
    await assert.rejects(q.drive.restore(req(),dest))
    assert.equal(q.calls.filter(r=>r.url.pathname===batch).length,1)
  }
})

test('Aliyun treats partial, stale and overdue tasks as unresolved and never retries a copy on account change',async()=>{
  for(const reply of [{state:'failed'},{state:'success',async_task_id:'different'},
    {state:'success',failed_count:1},{state:'unknown'},{state:'running'}]){
    const q=fixture([owner,{result:true},{responses:[outcome({async_task_id:'task1'})]},...Array(80).fill(reply)])
    await assert.rejects(q.drive.restore(req(),dest))
    assert.equal(q.calls.filter(r=>r.url.pathname===batch).length,1)
    assert.ok(q.calls.length<=83)
  }
  const q=fixture([owner,{result:true},(request,state)=>{state.active=false;return ok}])
  await assert.rejects(q.drive.restore(req(),dest),/已变更/)
  assert.equal(q.calls.length,3)
})

test('Aliyun distinguishes terminal task IDs, subrequest failures and conflicting destinations',async()=>{
  const success=fixture([owner,{result:true},{responses:[outcome({async_task_id:'working'})]},
    {state:'success',file_id:'complete',async_task_id:'working'}])
  assert.deepEqual(await success.drive.restore(req({parent:'inner',ancestors:['outer','inner']}),dest),['backup:complete'])
  for(const reply of [
    {responses:[{...outcome(saved),success:false}]},
    {responses:[outcome({...saved,state:'failed'})]},
    {responses:[outcome({...saved,error_code:500})]},
    {responses:[outcome({...saved,failed_count:1})]},
    {responses:[outcome({...saved,async_task_id:'bad\nvalue'})]}
  ]) {
    const q=fixture([owner,{result:true},reply,{state:'success'}])
    await assert.rejects(q.drive.restore(req(),dest))
    assert.equal(q.calls.length,3)
  }
  const duplicate=fixture([owner,{result:true},{responses:[outcome(saved),outcome(saved,'1')]}])
  await assert.rejects(duplicate.drive.restore(req({items:[file('a'),file('b')]}),dest))
  assert.equal(duplicate.calls.length,3)
})
