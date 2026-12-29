// Offline share, identity, destination and write receipts only.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const source={fs_id:'90071992547409937',path:'/原始 + 目录/文档.txt',server_filename:'文档.txt',isdir:0,size:5}
const directory={fs_id:'90071992547409939',path:'/根/目录',server_filename:'目录',isdir:1,size:0}
const target={fs_id:'90071992547409938',path:'/目标 + 目录',server_filename:'目标 + 目录',isdir:1,size:0}
const listing={errno:0,share_id:'90071992547409999',uk:'98765'}
const account={errno:0,uk:'12345'}
const meta=(...info)=>({errno:0,info})
const received=(file,fsId,changes={})=>({to_fs_id:fsId,to:target.path+'/'+file.server_filename,
  from_fs_id:file.fs_id,from:file.path,...changes})
const ack=(...list)=>({errno:0,extra:{list}})
const destId='98765000000000001'
const destReply=received(source,destId)
const selection=row=>({id:row.isdir?row.path:row.fs_id,folder:!!row.isdir,name:row.server_filename,
  bytes:row.size,grant:row.isdir?row.fs_id:undefined,download:''})

function fixture(replies=[],platform='baidu') {
  const state={cookie:'BDUSS=mock; STOKEN=session; BDCLND=unrelated',calls:[]}
  const rcp={
    Request:class{constructor(url,method,headers,body){
      Object.assign(this,{url:new URL(url),method,headers,body:new URLSearchParams(body)})
    }},
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {cancel(){},close(){},async fetch(query){
        state.calls.push(query)
        const value=replies.shift()
        const row=typeof value==='function'?value(state):value
        assert.ok(row,'unexpected request')
        return {statusCode:row.http??200,headers:row.headers??{},toString:()=>typeof row==='string'?row:JSON.stringify(row)}
      }}
    }
  }
  const hash={createHash:name=>{const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}}
  const {CookieDrive,BaiduShare}=loadDrive(['BaiduContent.ets','CookieDrive.ets','shares/BaiduShare.ets'],
    ['CookieDrive','BaiduShare'],{hash,rcp,accountCookie:async()=>state.cookie})
  state.drive=new CookieDrive(platform)
  state.share=new BaiduShare()
  state.list=(rows,envelope=listing,parent='/')=>{
    const grant=state.share.start(parent)
    grant.key='grant+/='
    BaiduShare.identity(grant,envelope)
    BaiduShare.restrictRestore(grant,envelope)
    grant.blocked=envelope.can_download===false
    const files=rows.map(selection)
    files.forEach((file,i)=>state.share.capture(grant,file,rows[i]))
    state.share.finish(grant,files)
    return files
  }
  state.request=(items=state.list([source]),parent='')=>{
    const request={items,platform:'baidu',shareId:'',token:'',code:'1234',parent,ancestors:parent?[parent]:[],destinationId:target.fs_id}
    state.share.restore(request)
    return request
  }
  return state
}

test('Baidu restores files and folders by exact numeric ID, including when only download was restricted',async()=>{
  const q=fixture([account,meta(target),ack(destReply),meta(target),ack(received(directory,'312'))])
  const files=q.list([source,directory],{...listing,can_download:false})
  const req=q.request(files)
  assert.ok(files.every(f=>f.downloadBlocked))
  assert.equal(req.owner,listing.uk)
  assert.equal(req.shareId,listing.share_id)
  assert.equal(req.token,'grant+/=')
  assert.deepEqual(req.details,[{id:source.fs_id,fsId:source.fs_id,path:source.path},
    {id:directory.path,fsId:directory.fs_id,path:directory.path}])
  assert.deepEqual(await q.drive.restore(req,target.path),[destId,'312'])
  assert.deepEqual(q.calls.map(r=>r.url.pathname),
    ['/rest/2.0/xpan/nas','/api/filemetas','/share/transfer','/api/filemetas','/share/transfer'])
  for(const [index,id] of [[2,source.fs_id],[4,directory.fs_id]]){
    const r=q.calls[index]
    assert.equal(r.method,'POST')
    assert.equal(r.url.origin,'https://pan.baidu.com')
    assert.equal(r.url.searchParams.get('ondup'),'newcopy')
    assert.equal(r.url.searchParams.get('from'),listing.uk)
    assert.equal(r.url.searchParams.get('shareid'),listing.share_id)
    assert.equal(r.url.searchParams.get('sekey'),'grant+/=')
    assert.equal(r.headers.Cookie,'BDUSS=mock; STOKEN=session; BDCLND=grant%2B%2F%3D')
    assert.equal(r.body.get('path'),target.path)
    assert.deepEqual(JSON.parse(r.body.get('fsidlist')),[id])
    assert.equal(r.body.get('force'),'1')
  }
  assert.ok(q.calls.every(r=>!r.url.toString().includes('1234&pwd')&&!r.url.href.includes('/filemanager')))
})

test('Only a confirmed owner copies original paths after verifying both source and target IDs',async()=>{
  const q=fixture([listing,meta(source,directory),meta(target),{errno:0}])
  const result=await q.drive.restore(q.request(q.list([source,directory])),target.path)
  assert.deepEqual(result,[])
  const writes=q.calls.filter(c=>c.method==='POST')
  assert.equal(writes.length,1)
  const [copy]=writes
  assert.equal(copy.url.pathname,'/api/filemanager')
  assert.equal(copy.url.searchParams.get('opera'),'copy')
  assert.equal(copy.url.searchParams.get('onnest'),'fail')
  assert.equal(copy.url.searchParams.has('sekey'),false)
  assert.deepEqual(JSON.parse(copy.body.get('filelist')),[source,directory].map(f=>({
    path:f.path,newname:f.server_filename,dest:target.path
  })))
  assert.deepEqual(JSON.parse(q.calls[1].url.searchParams.get('target')),[source.path,directory.path])
  assert.deepEqual(JSON.parse(q.calls[2].url.searchParams.get('target')),[target.path])
})

test('Baidu excludes stale rows, unrelated paths, missing IDs, and explicit save denials at any ancestor',()=>{
  for(const patch of [{can_save:false},{disable_transfer:1}]){
    const q=fixture()
    assert.throws(()=>q.request(q.list([source],{...listing,...patch})))
    assert.throws(()=>q.request(q.list([{...source,...patch}])))
    q.list([{...directory,...patch}])
    const children=q.list([{...source,path:directory.path+'/文档.txt'}],listing,directory.path)
    assert.throws(()=>q.request(children,directory.path))
  }
  const q=fixture()
  const files=q.list([source,directory])
  for(const patch of [{name:'other'},{bytes:99},{folder:true},{id:'601'}]) {
    assert.throws(()=>q.request([{...files[0],...patch}]))
  }
  assert.throws(()=>q.request([{...files[1],grant:'2'}]))
  assert.throws(()=>q.request(files,directory.path))
  assert.throws(()=>q.request([files[0],files[0]]))
  assert.throws(()=>q.request(q.list([{...directory,fs_id:undefined}])))
  assert.throws(()=>q.request(q.list([source],{errno:0})))
  q.list([])
  assert.throws(()=>q.request(files))
  assert.equal(q.calls.length,0)
})

test('Baidu blocks replaced sources or destinations, unknown owners and incomplete selection metadata before writing',async()=>{
  for(const replies of [
    [listing,meta({...source,fs_id:'999'})],
    [account,meta({...target,fs_id:'999'})],
    [listing,meta(source),meta({...target,isdir:0})],
    [{errno:0}], [{errno:-6}], [{errno:0,uk:''}]
  ]) {
    const q=fixture(replies)
    await assert.rejects(q.drive.restore(q.request(),target.path))
    assert.ok(q.calls.every(r=>r.method==='GET'))
  }
  for(const patch of [{platform:'pan115'},{shareId:'x'},{owner:''},{token:''},{token:'a\nb'},
    {destinationId:''},{details:[]},{details:[{id:source.fs_id,fsId:'2',path:source.path}]}]){
    const q=fixture([account,meta(target)])
    await assert.rejects(q.drive.restore({...q.request(),...patch},target.path))
    assert.ok(q.calls.every(r=>r.method==='GET'))
  }
})

test('Baidu never reports malformed, failed, partial or conflicting transfer receipts as success',async()=>{
  for(const value of [
    {errno:0},{errno:401},{errno:0,extra:{success:false,list:[destReply]}},ack(),ack(destReply,destReply),
    ...[{to_fs_id:''},{to_fs_id:'bogus'},{to:'/wrong/文档.txt'},{from_fs_id:'5'},
      {from:'/another'},{errno:1},{success:false},{isdir:1},{size:500}].map(p=>ack({...destReply,...p})),
    {http:302},{http:503},()=>{throw new Error('response lost')}
  ]){
    const q=fixture([account,meta(target),value,meta(target),ack(destReply)])
    await assert.rejects(q.drive.restore(q.request(),target.path))
    assert.equal(q.calls.filter(r=>r.method==='POST').length,1)
  }
})

test('Baidu detects an account change or cancellation before reusing a grant for a second request',async()=>{
  for(const when of ['profile','folder','write','cancel']){
    const swap=(step,response)=>q=>{
      if (when===step)q.cookie='BDUSS=different'
      if (when==='cancel'&&step==='write')q.drive.close()
      return response
    }
    const q=fixture([swap('profile',account),swap('folder',meta(target)),swap('write',ack(destReply)),meta(target),ack(received(directory,'312'))])
    await assert.rejects(q.drive.restore(q.request(q.list([source,directory])),target.path))
    assert.equal(q.calls.length,when==='profile'?1:when==='folder'?2:3)
  }
})
