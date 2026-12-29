import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { randomUUID } from 'node:crypto'

const source=['core/Providers.ts','core/Links.ts','search/SearchProbe.ts','cloud/Capabilities.ts',
  'cloud/ContentLinks.ts','cloud/Files.ts','cloud/ShareSession.ets','cloud/Restore.ts']
  .map(file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8'))
  .join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('rcp','util','canList','accountCookie','http',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {parseLinks,libraryLink,publicHistory,displayUrl,correctShareCode,nativeShare,ShareSession,ShareRestore,'+
  'route:aliyunShareRoute}')
const {parseLinks,libraryLink,publicHistory,displayUrl,correctShareCode,nativeShare,route}=load()
const id='QuickTransfer123'
const url='https://www.alipan.com/t/'+id

test('Aliyun normal and fast links keep their route through extraction, search, display and public storage',()=>{
  for(const host of ['alipan.com','www.alipan.com','aliyundrive.com','www.aliyundrive.com']){
    for(const prefix of ['/','/#/','#/']){
      for(const suffix of ['','/','?from=copy','/?from=copy']) {
        const raw='https://'+host+prefix+'t/'+id+suffix
        const clean='https://'+host+'/t/'+id
        assert.equal(nativeShare(raw),true,raw)
        const [link]=parseLinks('【快传】文件：'+raw+' 点击链接保存')
        assert.deepEqual([link.url,link.name,link.code,route(raw)?.fast],[clean,id,'',true])
        assert.equal(publicHistory(link),true)
        assert.equal(libraryLink(link)?.url,clean)
        assert.equal(displayUrl(raw),clean.slice(8))
        assert.equal(correctShareCode(link,'A123'),undefined)
      }
      const normal='https://'+host+prefix+'s/Share123?pwd=a123'
      const [share]=parseLinks(normal)
      assert.equal(nativeShare(normal),true)
      assert.deepEqual([share.name,share.code,route(normal)?.fast],['Share123','a123',false])
      assert.equal(libraryLink(share).url,'https://'+host+'/s/Share123')
    }
  }
  assert.equal(parseLinks('www.alipan.com/t/'+id)[0].url,url)
  const markdown='【快传】发了 课...件.zip, 快来看看 ['+url+']('+url+')\u00a0点击链接即可保存。'
  const mixed=parseLinks(markdown+'\nhttps://www.alipan.com/s/Share123 提取码：a123')
  assert.deepEqual(mixed.map(item=>[item.url,item.code]),[[url,''],['https://www.alipan.com/s/Share123','a123']])
  assert.deepEqual(parseLinks('['+url+']('+url+'Other)'),[])
})

test('fast transfer rejects non-share paths, unsafe hosts, suffixes and unrecognized private queries',()=>{
  const [link]=parseLinks(url)
  for(const bad of ['http://www.alipan.com/t/abc','https://untrusted.alipan.com/t/abc',
    'https://user@alipan.com/t/abc','https://www.alipan.com:443/t/abc','https://www.alipan.com.evil.invalid/t/abc',
    ...['/t/','/t/Quick-id','/t/Quick_a','/t/'+id+'/other','/t/'+id+'%2Fother','/help/t/'+id,
      '/help#/t/'+id,'/login?redirect='+url,'/?redirect='+url+'#/t/'+id,'/t/'+id+'?from=copy&token=private',
      '/s/abc?secret=private','/t/'+id+'?pwd=1234','/t/'+id+'#private','/t/'+'x'.repeat(129)].map(p=>'https://www.alipan.com'+p)
  ]) {
    assert.equal(route(bad),undefined,bad)
    assert.equal(nativeShare(bad),false,bad)
    assert.equal(parseLinks(bad).some(item=>item.platform==='aliyun'),false,bad)
    assert.equal(publicHistory({...link,url:bad}),false,bad)
    assert.equal(libraryLink({...link,url:bad,code:'1234'}),undefined,bad)
  }
})

const row={file_id:'source-1',type:'file',size:4,name:'课件.zip',revision_id:'v1',
  download_url:'https://cdn.alicloudccp.com/signature',thumbnail:'https://cdn.alicloudccp.com/thumbnail'}
const preview={share_id:id,name:'课件.zip 等文件',expiration:'2027-01-01T00:00:00Z',preview_file_list:[row],
  share_token:'ignored',file_count:19}
const bundle={id:'aliyun-fast-transfer:'+id,name:preview.name,folder:false,download:'',bytes:0,downloadBlocked:true}
const live=()=>true
function fixture(...responses) {
  const calls=[]
  const blocked=()=>assert.fail('Fast transfer must not read cookies, fetch regular files or use a redirect-following client')
  const rcp={
    Request:class {constructor(url,method,headers,body) {Object.assign(this,{url,method,headers,body})}},
    createSession:config=>{
      const call={config}
      calls.push(call)
      return {
        async fetch(request) {
          call.request=request
          assert.ok(responses.length,'unexpected network request')
          const reply=responses.shift()
          const value=typeof reply==='function'?await reply():reply
          const bytes=new TextEncoder().encode(value.raw??JSON.stringify(value))
          request.destination(bytes.slice(0,13).buffer)
          request.destination(bytes.slice(13).buffer)
          return {statusCode:value.http??200}
        },
        close(){call.closed=true},cancel(){call.cancelled=true}
      }
    }
  }
  const {ShareSession}=load(rcp,{generateRandomUUID:()=>randomUUID(),
    TextDecoder:{create:()=>({decodeToString:value=>new TextDecoder().decode(value)})}},()=>false,blocked,{createHttp:blocked})
  const create=(fields={})=>new ShareSession({...parseLinks(url)[0],...fields})
  return {calls,session:create(),create}
}

test('anonymous preview exposes just one package and fork verifies the same contents before a whole save',async()=>{
  const {session,calls}=fixture(preview,{...preview,preview_file_list:[{...row,thumbnail:'changed',download_url:'changed'}]})
  const files=await session.list('')
  assert.deepEqual(files,[bundle])
  assert.equal(session.shareId,id)
  assert.equal(session.grant(),'')
  assert.equal(session.usesAccount(),false)
  assert.equal(calls.length,1)
  assert.deepEqual(await session.fork().prepareRestore(files,[],live),{platform:'aliyun',shareId:id,items:[bundle],
    parent:'',ancestors:[],token:'',code:'',aliyunFast:true})
  assert.equal(calls.length,2)
  for(const {request,config,closed} of calls) {
    assert.equal(request.url,'https://api.aliyundrive.com/adrive/v1/share/getByAnonymous')
    assert.equal(request.method,'POST')
    assert.deepEqual(JSON.parse(request.body),{share_id:id})
    assert.equal(request.headers['X-Canary'],'client=web,app=adrive,version=v0.0.1')
    assert.equal(request.headers.Origin,'https://www.alipan.com')
    assert.equal(request.headers.Referer,'https://www.alipan.com/')
    assert.match(request.headers['X-Request-Id'],/^[a-f0-9-]{36}$/)
    assert.equal(Object.keys(request.headers).some(key=>/cookie|authorization|token/i.test(key)),false)
    assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
    assert.equal(closed,true)
  }
  assert.notEqual(calls[0].request.headers['X-Request-Id'],calls[1].request.headers['X-Request-Id'])
})

test('no nested listing, preview download, subset, passcode, invented selection or missing receipt is accepted',async()=>{
  const {session,calls,create}=fixture(preview)
  const forged={...bundle,id:row.file_id,download:row.download_url,downloadBlocked:false}
  await assert.rejects(session.prepareRestore([bundle],[],live))
  await assert.rejects(create({code:'1234'}).list(''))
  await assert.rejects(create({url:'https://www.alipan.com/help#/s/abc'}).list(''))
  await assert.rejects(create({url:url+'?token=discard'}).list(''))
  await assert.rejects(session.list('child'))
  await assert.rejects(session.list('',[bundle]))
  assert.equal(calls.length,0)
  await session.list('')
  for(const bad of [bundle,forged]){
    assert.throws(()=>session.publicDownload(bad),/整包/)
    await assert.rejects(session.direct(bad),/整包/)
    await assert.rejects(session.prepareDownload('',[bad],true),/整包/)
  }
  for(const files of [[],[forged],[bundle,bundle],[{...bundle,folder:true}],[{...bundle,bytes:4}],
    [{...bundle,download:row.download_url}],[{...bundle,downloadBlocked:false}],[{...bundle,restoreBlocked:true}]]) {
    await assert.rejects(session.fork().prepareRestore(files,[],live))
  }
  await assert.rejects(session.fork().prepareRestore([bundle],[bundle],live))
  await assert.rejects(session.fork().prepareRestore([bundle],[],()=>false))
  assert.equal(calls.length,1)
})

test('denied permissions at either level are respected, content changes invalidate the old selection',async()=>{
  for(const denied of [{can_save:false},{forbid_transfer:true},{preview_file_list:[{...row,can_save:0}]}]){
    const {session,calls}=fixture({...preview,...denied})
    const files=await session.list('')
    assert.deepEqual(files,[{...bundle,restoreBlocked:true}])
    await assert.rejects(session.fork().prepareRestore([bundle],[],live))
    assert.equal(calls.length,1)
  }
  for(const change of [{name:'其他课件'},{share_id:'different'},{can_transfer:false},{file_count:20},{version:'v2'},
    ...[{file_id:'source-2'},{name:'新课件.zip'},{size:30},{revision_id:'v2'},{version_id:'2'},{allow_save:false}]
      .map(p=>({preview_file_list:[{...row,...p}]}))]){
    const {session,calls}=fixture(preview,{...preview,...change})
    await session.list('')
    await assert.rejects(session.fork().prepareRestore([bundle],[],live))
    assert.equal(calls.length,2)
  }
})

test('invalid or expired packages fail closed, errors do not disclose replies or start login',async()=>{
  const {session}=fixture({...preview,name:' '})
  assert.equal((await session.list(''))[0].name,'阿里云盘快传')
  for(const fields of [{http:301},{http:302},{http:403},{success:false},{success:'false'},{raw:'<!DOCTYPE html>'},
    {errno:401},{status:'cancelled'},{errorCode:'401'},{is_deleted:true},{expired:true},{code:null},
    {share_id:'Other'},{name:'../bad'},{name:'a\u202eb'},{name:'a'.repeat(256)},{name:'https://example.org/a'},
    ...[null,{},[],[null],[[]],[{}],[row,row],[{...row,file_id:''}],[{...row,type:'bad'}],[{...row,share_id:'Other'}],
      [{...row,success:false}],[{...row,status:'failed'}],[{...row,deleted:true}],[{...row,size:[42]}]]
      .map(value=>({preview_file_list:value}))]
  ) {
    const {session,calls}=fixture({...preview,...fields})
    await assert.rejects(session.list(''))
    assert.equal(calls.length,1)
    assert.equal(calls[0].closed,true)
    assert.equal(session.loginRequired,false)
  }
  for(const [code,pattern] of [['ShareExpired',/链接已过期/],['ShareTokenlnvalid',/快传凭据已失效/],
    ['ShareMaxSaveUserCountExceed',/人数已达上限/],['Other',/快传/]]){
    const {session}=fixture({...preview,code,http:401,message:'private'})
    await assert.rejects(session.list(''),err=>pattern.test(err.message)&&!/private|登录/.test(err.message))
    assert.equal(session.loginRequired,false)
  }
})

test('anonymous transport bounds actual bytes and never displays private network exceptions',async()=>{
  const oversized=fixture({...preview,padding:'X'.repeat(1024*1024)})
  await assert.rejects(oversized.session.list(''),/快传/)
  assert.equal(oversized.calls[0].cancelled,true)
  assert.equal(oversized.calls[0].closed,true)
  const unavailable=fixture(()=>{throw new Error('https://example.org/private')})
  await assert.rejects(unavailable.session.list(''),e=>/快传/.test(e.message)&&!/private/.test(e.message))
  assert.equal(unavailable.calls[0].closed,true)
})

test('cancelled requests, stale ownership and failed refreshes cannot authorize a save',async()=>{
  let active=true
  const {session,calls}=fixture(preview,()=>{active=false;return preview},{http:500})
  await session.list('')
  await assert.rejects(session.fork().prepareRestore([bundle],[],()=>active))
  await assert.rejects(session.list(''))
  await assert.rejects(session.fork().prepareRestore([bundle],[],live))
  assert.equal(calls.length,3)
  const pending=fixture(()=>{pending.session.cancel();return preview})
  await assert.rejects(pending.session.list(''))
  assert.equal(pending.calls[0].cancelled,true)
  assert.equal(pending.calls[0].closed,true)
  await assert.rejects(pending.session.fork().prepareRestore([bundle],[],live))
  assert.equal(pending.calls.length,1)
})

test('restore confirmation accepts only a rechecked package and verifies all destination IDs, even beyond preview',async()=>{
  const {ShareRestore}=load()
  const {session}=fixture(preview,{...preview,preview_file_list:[{...row,file_id:'other'}]},preview)
  const files=await session.list('')
  let reads=0,writes=0
  const parent='drive:root'
  const directory={id:parent,name:'资源库',folder:true}
  const complete=[{id:'drive:first',name:'课件.zip'},{id:'drive:second',name:'说明.pdf'}]
  const drive={
    async list(folder) {assert.equal(folder,parent);reads++;return writes?complete:[]},
    async restore(request,folder) {
      assert.equal(folder,parent)
      assert.equal(request.aliyunFast,true)
      assert.deepEqual(request.items,[bundle])
      writes++
      return complete.map(file=>file.id)
    }
  }
  const stale=new ShareRestore()
  await assert.rejects(stale.run('aliyun',session.fork(),drive,files,[],parent,directory,live),/已变化/)
  assert.deepEqual([reads,writes,stale.submitted],[0,0,false])
  const restore=new ShareRestore()
  await restore.run('aliyun',session.fork(),drive,files,[],parent,directory,live)
  assert.deepEqual([reads,writes,restore.submitted],[2,1,true])
  assert.deepEqual(restore.confirmedRows,complete)
})
