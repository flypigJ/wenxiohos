// Offline fixtures for an explicit save into the signed-in personal account.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {driveFixture,loadDrive} from './support/drive.mjs'

const {DriveV1,Guangya} = loadDrive(['drives/DriveV1.ts','drives/Guangya.ts'],['DriveV1','Guangya'])
const platforms = ['xunlei','pikpak','guangya']
const request = (platform, ids=['file-a']) => ({
  platform, shareId:'share', code:'AB12', token:'share-token', parent:'0', ancestors:[],
  items:ids.map(id=>({id,name:id,bytes:42,modified:0,folder:false,download:''}))
})
const fixture = (platform,replies) => driveFixture(platform==='guangya'?Guangya:DriveV1,
  platform,replies,{verification:'account-challenge', access:'account-session'})
const restored = mapping => ({restore_status:'RESTORE_COMPLETE',params:{trace_file_ids:JSON.stringify(mapping)}})
const task = {restore_task_id:'restore-task'}
const completed = {phase:'PHASE_TYPE_COMPLETE'}
const status = (value,code=0) => ({code:0,data:{status:value,detail:{code}}})

test('Xunlei maps every restored ID in selection order, even in a wrapped response', async () => {
  const s = fixture('xunlei',[{data:restored({'file-b':'new-b','file-a':'new-a'})}])
  const r = request('xunlei',['file-a','file-b'])
  r.parent='sub'; r.ancestors=['sub']
  assert.deepEqual(await s.drive.restore(r,'0'),['new-a','new-b'])
  assert.equal(s.calls.length,1)
  const call=s.calls[0]
  assert.equal(call.method,'POST')
  assert.equal(call.path,'/drive/v1/share/restore')
  assert.deepEqual(call.payload,{share_id:'share',pass_code_token:r.token,parent_id:'',
    ancestor_ids:[],file_ids:['file-a','file-b'],specify_parent_id:true})
  assert.equal(call.headers.Authorization,'Bearer account-session')
  assert.equal(call.headers['X-Captcha-Token'],'account-challenge')
  const plain=fixture('xunlei',[{file_id:'one'}])
  assert.deepEqual(await plain.drive.restore({...request('xunlei'),token:'',code:''},'dir'),['one'])
})

test('Xunlei refuses duplicate, missing or contradictory trace mappings without repeating a write',async()=>{
  for(const response of [restored({'file-a':'one'}),restored({'file-a':'one','file-b':'one'}),
    restored({'file-a':'one','other':'other'}),{file_id:'one'},
    {...restored({'file-a':'one','file-b':'two'}),restore_status:'RESTORE_FAILED'},
    {...restored({'file-a':'one','file-b':'two'}),success:false},
    {...restored({'file-a':'one','file-b':'two'}),status:500},
    {...restored({'file-a':'one','file-b':'two'}),errno:7}]) {
    const s=fixture('xunlei',[response])
    await assert.rejects(s.drive.restore(request('xunlei',['file-a','file-b']),'dir'))
    assert.equal(s.calls.length,1)
  }
  for(const response of [{params:{trace_file_ids:'not-json'},file_id:'one'},
    {params:{trace_file_ids:'{"file-a":9223372036854775807}'}},
    {...restored({'file-a':'one'}),restore_status:'RESTORE_PROCESSING'},
    {...restored({'file-a':'one'}),file_id:'other'}, {file_id:'bad/id'}]) {
    const s=fixture('xunlei',[response])
    await assert.rejects(s.drive.restore(request('xunlei'),'dir'))
  }
})

test('PikPak keeps nested ancestry, batches in groups of 100, and polls each issued task once at a time',async()=>{
  const ids=Array.from({length:101},(_,i)=>'file-'+i)
  const r={...request('pikpak',ids),parent:'sub',ancestors:['outer','sub']}
  const s=fixture('pikpak',[task,{id:'restore-task',phase:'PHASE_TYPE_RUNNING'},completed,
    {restore_task_id:'second'},completed])
  assert.deepEqual(await s.drive.restore(r,'dir'),[])
  assert.deepEqual(s.calls.map(c=>c.path),['/drive/v1/share/restore','/drive/v1/tasks/restore-task',
    '/drive/v1/tasks/restore-task','/drive/v1/share/restore','/drive/v1/tasks/second'])
  for(const [i,call] of s.calls.filter(c=>c.method==='POST').entries()) {
    assert.deepEqual(call.payload,{share_id:'share',pass_code_token:r.token,parent_id:'dir',
      ancestor_ids:['outer','sub'],file_ids:ids.slice(i*100,(i+1)*100),specify_parent_id:true})
  }
  for(const call of s.calls.filter(c=>c.method==='GET')) assert.equal(call.body,undefined)
})

test('PikPak rejects expired shares, mismatched tasks, failed replies, and never replays a timed-out restore',async()=>{
  for(const replies of [[{share_status:'EXPIRED',...task}],[{}],[{restore_task_id:'../invalid'}],
    [task,{...completed,id:'different'}],[task,{...completed,error_code:401}],
    [task,{...completed,status:'denied'}],[task,{...completed,state:false}],
    [task,{phase:'PHASE_TYPE_ERROR'}],[task,{phase:'PHASE_TYPE_CANCELED'}],
    [task,new Error('账号已切换')],[task,...Array(60).fill({phase:'PHASE_TYPE_RUNNING'})]]) {
    const count=replies.length
    const s=fixture('pikpak',replies)
    await assert.rejects(s.drive.restore(request('pikpak'),'0'))
    assert.equal(s.calls.filter(c=>c.method==='POST').length,1)
    assert.equal(s.calls.length,count)
  }
})

test('Guangya uses a share grant in the body, and accepts synchronous or verified asynchronous completion',async()=>{
  const now=fixture('guangya',[{code:0,data:{}}])
  assert.deepEqual(await now.drive.restore(request('guangya'),'0'),[])
  assert.deepEqual(now.calls[0].payload,{accessToken:'share-token',fileIds:['file-a'],parentId:''})
  assert.equal(now.calls[0].headers.Authorization,'Bearer account-session')
  assert.equal(now.calls[0].path,'/userres/v1/restore_share')
  const s=fixture('guangya',[{code:'0',data:{taskId:'job'}},status(1),status(2)])
  assert.deepEqual(await s.drive.restore(request('guangya'),'dir'),[])
  assert.equal(s.calls[0].payload.parentId,'dir')
  for(const call of s.calls.slice(1)) {
    assert.equal(call.path,'/userres/v1/get_task_status')
    assert.deepEqual(call.payload,{taskId:'job'})
  }
  assert.equal(s.calls.length,3)
})

test('Guangya rejects explicit refusal, partial failures and contradictory task results',async()=>{
  const job={code:0,data:{taskId:'job'}}
  for(const replies of [[{code:157,data:{}}],[{code:0,data:{success:false}}],[status(3)],
    [{code:0,data:{error_code:157}}],[{code:0,data:{detail:{code:157}}}],
    [{code:0,data:{code:157}}],[{code:0,data:{status:1}}],[status(2,157)],[job,status(2,157)],
    [job,status(3)],[job,{code:0,data:{status:2,detail:{}}}],
    [job,{code:0,data:{status:2,detail:{code:0},taskId:'wrong'}}],
    [job,...Array(80).fill(status(1))]]) {
    const count=replies.length
    const s=fixture('guangya',replies)
    await assert.rejects(s.drive.restore(request('guangya'),'0'))
    assert.equal(s.calls.filter(c=>c.path.endsWith('/restore_share')).length,1)
    assert.equal(s.calls.length,count)
  }
})

test('Restore rejects a wrong platform, unbound grants, invalid ancestors or duplicated IDs before any request',async()=>{
  for(const platform of platforms) {
    for(const patch of [{platform:'foreign'},{token:''},{token:'bad\nheader'},{shareId:'../other'},
      {items:[]},{items:request(platform,['x','x']).items},{items:request(platform,['nested/bad']).items},
      {items:[{...request(platform).items[0],space:true}]},{items:[{...request(platform).items[0],readOnly:true}]},
      {items:[{...request(platform).items[0],restoreBlocked:true}]},{token:'account-session'}]) {
      const s=fixture(platform,[])
      await assert.rejects(s.drive.restore({...request(platform),...patch},'0'))
      assert.equal(s.calls.length,0)
    }
    const s=fixture(platform,[])
    await assert.rejects(s.drive.restore(request(platform),'../dir'))
    assert.equal(s.calls.length,0)
  }
  const nested=fixture('pikpak',[])
  await assert.rejects(nested.drive.restore({...request('pikpak'),parent:'child',ancestors:['other']},'0'))
  assert.equal(nested.calls.length,0)
})

test('Account revocation aborts the first restore response or the next task poll without another write',async()=>{
  for (const platform of platforms) {
    const login={platform,access:'account-session',device:'device',client:'web',cookie:false}
    const calls=[]
    const AccountStore={confirm:async()=>!calls.length,valid:()=>platform!=='xunlei'}
    const rcp={
      Request:class {
        constructor(url,method,headers,body) { Object.assign(this,{url,method,headers,body}) }
      },
      createSession:options=>({
        close(){},
        async fetch(req) {
          calls.push({req,options})
          const data=platform==='pikpak'?task:platform==='guangya'?{code:0,data:{taskId:'job'}}:restored({'file-a':'file-b'})
          return {statusCode:200,toString:()=>JSON.stringify(data)}
        }
      })
    }
    const api=loadDrive(['drives/Transport.ets','drives/DriveV1.ts','drives/Guangya.ts'],
      ['DriveTransport','DriveV1','Guangya'],{AccountStore,rcp})
    const Adapter=platform==='guangya'?api.Guangya:api.DriveV1
    const drive=new Adapter(login,new api.DriveTransport(login))
    await assert.rejects(drive.restore(request(platform),'0'),/登录状态已变更/)
    assert.equal(calls.length,1)
    const {req,options}=calls[0]
    assert.equal(req.method,'POST')
    assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
    assert.equal(req.headers.Authorization,'Bearer account-session')
    assert.doesNotMatch(req.url,/account-session|share-token|AB12/)
    assert.doesNotMatch(req.body,/account-session|AB12/)
  }
})
