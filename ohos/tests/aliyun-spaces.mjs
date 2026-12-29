import assert from 'node:assert/strict'
import { test } from 'node:test'
import { driveFixture, loadDrive } from './support/drive.mjs'

const profile = '/v2/user/get'
const register = '/users/v1/users/device/create_session'
const albums = '/adrive/v1/user/albums_info'
const list = '/adrive/v3/file/list'
const ok = {result:true}
const empty = {items:[]}
const photo = {drive_id:'33',type:'file',file_id:'photo',name:'photo.jpg',size:12}
const album = {code:200,data:{driveId:'33',userId:'alice',canWrite:false}}

function fixture() {
  const signed = []
  let now = 1_800_000_000_000
  const {Aliyun} = loadDrive(['drives/Aliyun.ets'],['Aliyun'],{
    Date:class extends Date { static now() { return now } },
    signDevice:async(device,user)=>{
      signed.push([user,device])
      return {signature:user+'-'+device+'-'+signed.length,publicKey:'test-key'}
    }
  })
  function open(user,replies,device='phone') {
    const account = {user_id:user,resource_drive_id:'11',backup_drive_id:'22'}
    return driveFixture(Aliyun,'aliyun',[account,...replies],
      {subject:user,access:'token-'+user,device})
  }
  return {signed,open,advance:ms=>{now+=ms}}
}

const paths = target => target.calls.map(call=>call.url.pathname)

test('fresh Aliyun readers recheck album membership before listing a restored root or nested folder',async()=>{
  const {open,signed}=fixture()
  const root=open('alice',[ok,album,{items:[{...photo,parent_file_id:'root'}]}])
  const [first]=await root.drive.list('33:root')
  assert.deepEqual(paths(root),[profile,register,albums,list])
  assert.deepEqual(root.calls[2].payload,{})
  assert.deepEqual([first.id,first.spaceId,first.readOnly],['33:photo','33:root',true])
  await assert.rejects(root.drive.writeName('33:root','no'),/仅支持/)
  await assert.rejects(root.drive.uploadTarget('33:root'),/仅支持/)
  assert.equal(root.calls.length,4)
  const child=open('alice',[empty,album,{items:[{...photo,parent_file_id:'holiday'}]},
    {file_id:'photo',drive_id:'33',size:12,url:'https://cdn.example.org/photo'}])
  await child.drive.list('11:root')
  assert.deepEqual(paths(child),[profile,list])
  const [second]=await child.drive.list('33:holiday')
  assert.deepEqual(paths(child),[profile,list,albums,list])
  assert.equal(child.calls[3].payload.drive_id,'33')
  assert.equal(child.calls[3].payload.parent_file_id,'holiday')
  assert.equal(second.readOnly,true)
  assert.equal(await child.drive.direct(second),'https://cdn.example.org/photo')
  assert.deepEqual(signed,[['alice','phone']])
})

test('unknown drives and mismatched or revoked albums never receive a directory request',async()=>{
  for(const reply of [{data:{driveId:'44'}},{data:{driveId:'33',userId:'bob'}},
    {data:{driveId:'33',userId:'alice',user_id:'bob'}},
    {data:{driveId:'33',can_read:false}},{data:{driveId:'33',canRead:false}},new Error('offline')]){
    const {open}=fixture()
    const a=open('alice',[ok,reply])
    await assert.rejects(a.drive.list('33:root'),/具体目录/)
    assert.deepEqual(paths(a),[profile,register,albums])
    assert.deepEqual(a.calls[2].payload,{})
  }
  const {open}=fixture()
  const malformed=open('alice',[])
  await assert.rejects(malformed.drive.list('33:bad:root'),/具体目录/)
  assert.deepEqual(paths(malformed),[profile])
})

test('parallel reads on one new adapter share the profile and album discovery',async()=>{
  const {open}=fixture()
  const folder=call=>({items:[{...photo,parent_file_id:call.payload.parent_file_id}]})
  const a=open('alice',[ok,album,folder,folder])
  const results=await Promise.all([a.drive.list('33:root'),a.drive.list('33:holiday')])
  assert.deepEqual(paths(a),[profile,register,albums,list,list])
  assert.deepEqual(results.map(([row])=>[row.id,row.readOnly]),[['33:photo',true],['33:photo',true]])
})

test('a revoked album cannot return stale rows or fetch another page while refreshing spaces',async()=>{
  const {open}=fixture()
  const started=Promise.withResolvers()
  const wait=Promise.withResolvers()
  const a=open('alice',[ok,album,()=>{started.resolve();return wait.promise},
    {data:{driveId:'33',canRead:false}}])
  const result=assert.rejects(a.drive.list('33:root'),/请重新选择空间/)
  await started.promise
  try {
    assert.deepEqual((await a.drive.list('@spaces')).map(item=>item.id),['11:root','22:root'])
  } finally {
    wait.resolve({items:[photo],next_marker:'second'})
    await result
  }
  assert.deepEqual(paths(a),[profile,register,albums,list,albums])
})

test('Aliyun coalesces parallel sessions only for the same confirmed user and device',async()=>{
  const {open,signed}=fixture()
  const wait=Promise.withResolvers()
  const started=Promise.withResolvers()
  const a=open('alice',[()=>{started.resolve();return wait.promise},empty])
  const again=open('alice',[empty])
  const b=open('bob',[ok,empty,empty])
  const first=a.drive.list('11:root')
  await started.promise
  const both=Promise.allSettled([first,again.drive.list('11:root'),b.drive.list('11:root')])
  await new Promise(resolve=>setImmediate(resolve))
  const before=paths(b)
  wait.resolve(ok)
  const results=await both
  assert.deepEqual(before,[profile,register,list])
  assert.deepEqual(results.map(row=>row.status),['fulfilled','fulfilled','fulfilled'])
  assert.deepEqual(paths(again),[profile,list])
  const fresh=open('alice',[empty])
  await fresh.drive.list('22:root')
  await b.drive.list('22:root')
  assert.deepEqual(signed,[['alice','phone'],['bob','phone']])
  for(const [target,user,id] of [[a,'alice',1],[again,'alice',1],[fresh,'alice',1],[b,'bob',2]]){
    for(const request of target.calls.slice(1)){
      assert.equal(request.headers.Authorization,'Bearer token-'+user)
      assert.equal(request.headers['X-Signature'],user+'-phone-'+id)
    }
  }
})

test('a failed registration cools down only its own Aliyun user/device pair',async()=>{
  const {open,signed,advance}=fixture()
  const failed=open('alice',[{result:false}])
  await assert.rejects(failed.drive.list('11:root'),/未确认设备会话/)
  const b=open('bob',[ok,empty])
  await b.drive.list('11:root')
  const tablet=open('alice',[ok,empty],'tablet')
  await tablet.drive.list('11:root')
  advance(59_999)
  const retry=open('alice',[ok,empty])
  await assert.rejects(retry.drive.list('11:root'),/稍后再试/)
  assert.deepEqual(paths(retry),[profile])
  advance(1)
  await retry.drive.list('11:root')
  assert.deepEqual(signed,[['alice','phone'],['bob','phone'],['alice','tablet'],['alice','phone']])
})

test('late invalid-session replies cannot evict another user or a replacement session',async()=>{
  const {open,signed}=fixture()
  const wait=Promise.withResolvers()
  const started=Promise.withResolvers()
  const old=open('alice',[ok,()=>{started.resolve();return wait.promise}])
  const delayed=assert.rejects(old.drive.list('11:root'),/设备会话已过期/)
  await started.promise
  const b=open('bob',[ok,empty,empty])
  await b.drive.list('11:root')
  const a=open('alice',[{code:'DeviceSessionNotFound'},ok,empty,empty])
  try {
    await assert.rejects(a.drive.list('11:root'),/设备会话已过期/)
    await b.drive.list('11:root')
    await a.drive.list('11:root')
  } finally {
    wait.resolve({code:'InvalidDeviceSession'})
    await delayed
  }
  await a.drive.list('11:root')
  assert.deepEqual(signed,[['alice','phone'],['bob','phone'],['alice','phone']])
  assert.equal(a.calls.at(-1).headers['X-Signature'],'alice-phone-3')
})
