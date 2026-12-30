// Authorized, synthetic mobile-cloud share operations. No browser or account traffic.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const platform='c139'
const account='13800000000'
const authorization='Basic '+Buffer.from('pc:'+account+':fake-session').toString('base64')
const file={id:'source-file',name:'a.txt',bytes:20,folder:false,download:''}
const second={...file,id:'source-two',name:'b.txt'}
const folder={id:'source-folder',name:'photos',bytes:0,folder:true,download:''}
const input={platform,shareId:'resolved-link-1',items:[file],parent:'root',ancestors:[],code:'1234',token:''}
const ok=data=>({resultCode:'0',data})
const start=ok({taskID:'task-1'})
const one={srcId:file.id,rstId:'saved-file',reason:'0'}
const two={srcId:second.id,rstId:'saved-two',reason:'0000'}
const complete=(rows=[one],task={},other={})=>ok({batchOprTask:{taskID:'task-1',taskStatus:2,progress:100,...task},
  contentList:{idRspInfo:rows},...other})
const prefix='fixture-packet:'
function fixture(replies,options={}){
  const s={active:true,requests:[],packed:[],closed:0}
  const login={platform,access:'authorization='+encodeURIComponent(authorization)+'; skey=do-not-send; ud_id=private',
    cookie:true,...options.login}
  const AccountStore={restoreBound:()=>undefined,active:()=>s.active?login:undefined,valid:l=>s.active&&l===login,
    confirm:async l=>s.active&&l===login&&!options.deny,legacy:()=>false}
  const crypto={createMd(algo){
    const h=createHash(algo)
    return {async update(v){h.update(v.data)},async digest(){return {data:h.digest()}}}
  }}
  const rcp={Request:class {constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    createSession:config=>({async fetch(req){
      const index=s.requests.length
      s.requests.push({config,...req})
      let reply=replies[index]
      if(typeof reply==='function')reply=reply(s)
      if(reply instanceof Error)throw reply
      if(!reply)throw new Error('unexpected request')
      const text=options.raw??(options.packed?prefix:'')+JSON.stringify(reply)
      req.destination(new TextEncoder().encode(text).buffer)
      return {statusCode:options.status??200,headers:{}}
    },cancel(){},close(){s.closed++}})}
  const {Mobile}=loadDrive(['drives/Session.ets','drives/RestoreTransport.ets','drives/Mobile.ets'],['Mobile'],{
    rcp,AccountStore,crypto,
    packShare:async (plain,mobile)=>{assert.equal(mobile,true);s.packed.push(JSON.parse(plain));return prefix+plain},
    unpackShare:async (value,mobile)=>{assert.equal(mobile,true);assert.ok(value.startsWith(prefix));return value.slice(prefix.length)}
  })
  s.drive=new Mobile(login,{close(){},send(){throw new Error('wrong service')}})
  s.save=(request=input,target='0')=>s.drive.restore(request,target)
  return s
}

test('Mobile restores the selected file and directory IDs to a personal destination, then verifies every source',async()=>{
  for(const target of ['0','chosen-directory']){
    const s=fixture([start,complete([],{taskStatus:1,progress:10}),complete([two,one])],{packed:target==='0'})
    const selection={...input,items:[file,folder,second]}
    const old=JSON.stringify(selection)
    assert.deepEqual(await s.save(selection,target),[one.rstId,'',two.rstId])
    assert.equal(JSON.stringify(selection),old)
    assert.equal(s.closed,3)
    const root='https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IBatchOprTask/'
    assert.deepEqual(s.requests.map(r=>r.url),['createOuterLinkBatchOprTask','queryBatchOprTaskDetail',
      'queryBatchOprTaskDetail'].map(action=>root+action))
    for(const req of s.requests){
      assert.equal(req.method,'POST')
      assert.equal(req.config.requestConfiguration.transfer.autoRedirect,false)
      assert.equal(req.headers.Authorization,authorization)
      assert.equal(req.headers.Cookie,undefined)
      assert.equal(req.headers['mcloud-skey'],undefined)
      assert.ok(!JSON.stringify(req.headers).includes('do-not-send'))
      assert.ok(req.body.startsWith(prefix))
      assert.match(req.headers['mcloud-sign'],/,\w{16},[A-F0-9]{32}$/)
    }
    const create=s.packed[0].createOuterLinkBatchOprTaskReq
    assert.equal(create.msisdn,account)
    assert.equal(create.linkID,input.shareId)
    assert.equal(create.taskInfo.linkID,input.shareId)
    assert.deepEqual(create.taskInfo.contentInfoList,['/source-file','/source-two'])
    assert.deepEqual(create.taskInfo.catalogInfoList,[folder.id])
    assert.equal(create.taskInfo.newCatalogID,target==='0'?'root':target)
    assert.equal(create.needPassword,true)
    assert.equal(create.taskInfo.needPassword,true)
    assert.deepEqual(s.packed[0].commonAccountInfo,{account,accountType:1})
    assert.equal(s.packed[1].queryBatchOprTaskDetailReq.taskID,'task-1')
  }
})

test('Mobile refuses incomplete, duplicated, foreign and failed source receipts even after overall success',async()=>{
  for(const reply of [
    complete([]),complete([{...one,reason:'denied'}]),complete([{...one,rstId:''}]),
    complete([{...one,rstId:'@family:1'}]),complete([two]),complete([one,one]),complete([one,two]),
    complete([one],{taskStatus:'failed'}),complete([one],{taskStatus:3}),complete([one],{taskID:'other'}),
    complete([one],{progress:107}),complete([one],{error_code:9}),complete([one],{},{resultCode:403}),
    {resultCode:'200000401',data:complete().data}
  ]){
    const s=fixture([start,reply])
    await assert.rejects(s.save())
    assert.equal(s.requests.length,2)
  }
  const ambiguous=fixture([start,complete([one,{...two,rstId:one.rstId}])])
  await assert.rejects(ambiguous.save({...input,items:[file,second]}))
  const timeout=fixture([start,...Array(40).fill(complete([],{taskStatus:1,progress:99}))])
  await assert.rejects(timeout.save(),/超时/)
  assert.equal(timeout.requests.length,41)
})

test('Mobile rejects unresolved commands, foreign accounts, duplicate IDs and family destinations before writing',async()=>{
  for(const bad of [{platform:'pan123'},{shareId:''},{shareId:'口令#x'},{items:[]},{items:[file,file]},
    {items:[{...file,id:'/changed'}]},{items:[{...file,readOnly:true}]},{items:[{...file,restoreBlocked:true}]},{items:[{...file,spaceId:'@c139:family'}]}]){
    const s=fixture([start,complete()])
    await assert.rejects(s.save({...input,...bad}))
    assert.equal(s.requests.length,0)
  }
  for(const opts of [{login:{platform:'wopan'}},{login:{cookie:false}},{deny:true},{login:{access:'skey=private'}}]){
    const s=fixture([],opts)
    await assert.rejects(s.save())
    assert.equal(s.requests.length,0)
  }
  const s=fixture([start,complete()])
  await assert.rejects(s.save(input,'@c139:home'))
  assert.equal(s.requests.length,0)
})

test('Mobile never retries an uncertain creation or polls after logout and disposal',async()=>{
  for(const [initial,opts] of [[start,{status:307}],[start,{status:401}],[start,{status:403}],[start,{status:429}],
    [ok({})],[ok({taskID:'0'})],[new Error('late close')],[s=>{s.active=false;return start}],
    [s=>{s.drive.close();return start}],[start,{raw:'x'.repeat(1048577)}]]){
    const s=fixture([initial],opts)
    await assert.rejects(s.save())
    assert.equal(s.requests.length,1)
  }
})
