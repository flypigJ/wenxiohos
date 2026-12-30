// Offline fixtures exercise actual adapters and authenticated routing, with no service traffic.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { woHash } from './support/wopan-hash.mjs'
import { createHash } from 'node:crypto'
import { driveFixture, loadDrive } from './support/drive.mjs'

const wrapped = data => ({STATUS:'200',RSP:{RSP_CODE:'0000',DATA:data}})
const ok = data => ({resultCode:'0000',data})
const fileUrl = 'https://cdn.example.org/demo'

async function verifyReadOnly(drive, calls, root, file) {
  assert.equal(root.space,true)
  assert.equal(root.readOnly,true)
  assert.equal(root.spaceId,root.id)
  assert.equal(file.readOnly,true)
  assert.equal(file.spaceId,root.id)
  const before=calls.length
  const personal={id:'10',spaceId:'0',name:'ordinary',folder:false}
  await assert.rejects(drive.writeName(root.id,'new'),/仅支持浏览/)
  await assert.rejects(drive.writeName('0','renamed',file),/仅支持浏览/)
  await assert.rejects(drive.change([file]),/仅支持浏览/)
  await assert.rejects(drive.change([personal,file]),/仅支持浏览/)
  await assert.rejects(drive.change([personal],root.id),/仅支持浏览/)
  await assert.rejects(drive.change([{...file,readOnly:false,spaceId:'0'}],'0'),/仅支持浏览/)
  await assert.rejects(drive.change([{...file,id:'10',readOnly:false}]),/仅支持浏览/)
  await assert.rejects(drive.direct({...file,spaceId:'0'}),/空间/)
  await assert.rejects(drive.list(root.id+':d:never-issued'),/空间/)
  assert.equal(calls.length,before,'writes and invented IDs must stop before transport')
}

test('Aliyun fetches the optional album only on demand, deduplicates IDs and respects its write flags',async()=>{
  const {Aliyun}=loadDrive(['drives/Aliyun.ets'],['Aliyun'],{
    signDevice:async()=>({signature:'fixture',publicKey:'fixture'})
  })
  const owner={user_id:'person',resource_drive_id:'11',backup_drive_id:'22',default_drive_id:'22'}
  const {drive,calls}=driveFixture(Aliyun,'aliyun',[owner,{result:true},
    {code:200,data:{driveId:'33',userId:'person',canWrite:false}},
    {items:[{drive_id:'33',type:'file',file_id:'photo',name:'photo.jpg',size:12}]},
    {drive_id:'33',file_id:'photo',size:12,url:fileUrl},
    {code:200,data:{driveId:'22'}},{data:{driveId:'99',userId:'someone-else'}},new Error('not available')])
  const roots=await drive.list('0')
  assert.deepEqual(roots.map(f=>[f.name,f.spaceId]),[['资源库','11:root'],['备份盘','22:root']])
  assert.equal(calls.length,1)
  const all=await drive.list('@spaces')
  const album=all[2]
  assert.deepEqual([album.name,album.id,album.spaceId,album.readOnly],['相册','33:root','33:root',true])
  assert.equal(calls[2].url.pathname,'/adrive/v1/user/albums_info')
  const [photo]=await drive.list(album.id)
  assert.equal(photo.spaceId,album.id)
  assert.equal(photo.readOnly,true)
  assert.equal(await drive.direct(photo),fileUrl)
  assert.equal(calls[4].payload.drive_id,'33')
  const personal={id:'11:regular',name:'regular',folder:false,spaceId:'11:root'}
  album.readOnly=false
  await assert.rejects(drive.writeName(album.id,'new'),/仅支持/)
  await assert.rejects(drive.change([personal],album.id),/仅支持/)
  await assert.rejects(drive.change([personal,photo]),/仅支持/)
  await assert.rejects(drive.change([{...personal,spaceId:album.id}]),/不匹配/)
  assert.equal(calls.length,5)
  album.id='99:root'
  await assert.rejects(drive.list(album.id),/具体目录/)
  assert.deepEqual(await drive.list('@spaces'),roots)
  await assert.rejects(drive.direct(photo),/具体目录/)
  assert.deepEqual(await drive.list('@spaces'),roots)
  assert.deepEqual(await drive.list('@spaces'),roots)
})

test('Wopan keeps equal personal/family file IDs separate, and a revoked household loses access',async()=>{
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    woHash,woEnvelope:async raw=>raw,woHeader:async(key,channel)=>({key,channel})
  })
  const entry={id:'42',type:'1',name:'file.zip',size:12}
  const {drive,calls}=driveFixture(Wopan,'wopan',[
    {files:[{...entry,fid:'own'}]},
    {defaultHomeId:'household',defaultHomeName:'家庭相册'},
    {familyId:'household',files:[{...entry,fid:'shared'}]},
    {list:[{fid:'own',downloadUrl:fileUrl+'/own'}]},
    {list:[{fid:'shared',downloadUrl:fileUrl+'/shared'}]},
    {defaultHomeId:'0'}
  ].map(wrapped))
  const [own]=await drive.list('0')
  assert.equal(own.spaceId,'0')
  const [home,root]=await drive.list('@spaces')
  assert.deepEqual([home.id,home.spaceId,root.name],['0','0','家庭相册'])
  const [shared]=await drive.list(root.id)
  assert.notEqual(own.id,shared.id)
  const args=calls.map(call=>JSON.parse(call.payload.body.param))
  assert.equal(args[0].spaceType,'0')
  assert.deepEqual([args[2].familyId,args[2].spaceType,args[2].parentDirectoryId],['household','1','0'])
  assert.equal(await drive.direct(own),fileUrl+'/own')
  assert.equal(await drive.direct(shared),fileUrl+'/shared')
  await verifyReadOnly(drive,calls,root,shared)
  assert.deepEqual(await drive.list('@spaces'),[home])
  await assert.rejects(drive.direct(shared),/空间已变化/)
  await assert.rejects(drive.list(root.id),/空间已变化/)
  assert.equal(calls.length,6)
})

const crypto={createMd:algo=>{
  const hash=createHash(algo)
  return {async update(v){hash.update(v.data)},async digest(){return {data:hash.digest()}}}
}}
function mobileFixture(responses,envelope=ok) {
  const {Mobile}=loadDrive(['drives/Session.ets','drives/Mobile.ets'],['Mobile'],{crypto})
  const basic=Buffer.from('pc:fixture-account:session').toString('base64')
  return driveFixture(Mobile,'c139',responses.map(envelope),{
    cookie:true,access:'authorization=Basic%20'+encodeURIComponent(basic)+'; ud_id=guest-domain; skey=fixture'
  })
}
const household={familyCloudList:[{cloudID:'h-1',cloudName:'共享空间'}],totalCount:1}
const parent={path:'root:/main',totalCount:1,cloudCatalogList:[{catalogID:'dir1',catalogName:'docs'}]}
const child={path:'root:/main/dir1',totalCount:1,cloudContentList:[{
  contentID:'doc1',contentName:'test.jpg',contentSize:'1024',thumbnailUrls:[{url:'https://yun.139.com/thumb'}]
}]}

test('Mobile propagates household, row and page restrictions without disabling browsing or another space',async()=>{
  for(const mode of ['envelope','family','directory','page']){
    const roots=mode==='family'?{...household,familyCloudList:[{...household.familyCloudList[0],allowDownload:0}]}:household
    const dirs=mode==='directory'?{...parent,cloudCatalogList:[{...parent.cloudCatalogList[0],canDownload:false}]}:
      mode==='page'?{...parent,result:{downloadBlocked:true}}:parent
    const {drive,calls}=mobileFixture([{...roots},dirs,child],(data,i)=>i===0&&mode==='envelope'?{...ok(data),canDownload:false}:ok(data))
    const [own,home]=await drive.list('@spaces')
    assert.ok(!own.downloadBlocked)
    assert.equal(!!home.downloadBlocked,mode==='envelope'||mode==='family')
    const [dir]=await drive.list(home.id)
    const [file]=await drive.list(dir.id)
    assert.equal(dir.downloadBlocked,true)
    assert.equal(file.downloadBlocked,true)
    await assert.rejects(drive.direct(file),/可下载/)
    assert.equal(calls.length,3)
  }
})

test('Mobile rechecks an in-flight ticket and requires a fresh listing after withdrawal and reapproval',async()=>{
  let complete,requested
  const pending=new Promise(resolve=>{complete=resolve})
  const start=new Promise(resolve=>{requested=resolve})
  const {drive,calls}=mobileFixture([household,parent,child,()=>{requested();return pending},
    {...household,canDownload:false},household,parent,child],data=>typeof data==='function'?data:ok(data))
  const list=async()=>{
    const [,home]=await drive.list('@spaces')
    const [dir]=await drive.list(home.id)
    return (await drive.list(dir.id))[0]
  }
  const old=await list()
  const first=drive.direct(old)
  await start
  await drive.list('@spaces')
  const fresh=await list()
  complete(ok({contentID:'doc1',downloadURL:fileUrl}))
  await assert.rejects(first,/空间/)
  await assert.rejects(drive.direct(old),/空间/)
  assert.notEqual(old.grant,fresh.grant)
  assert.equal(calls.length,8)
})

test('Tianyi respects family and directory denials, including empty pages, without locking sibling folders',async()=>{
  const {Tianyi,familyPageDenied}=loadDrive(['drives/Tianyi.ts'],['Tianyi','familyPageDenied'])
  const homes={familyInfoResp:[{familyId:'1',canDownload:false},{familyId:'2'}]}
  const folders={fileListAO:{folderList:[{id:'11',name:'资料',downloadBlocked:1},{id:'12',name:'笔记'}],count:2}}
  const files={fileListAO:{fileList:[{id:'3',name:'text.txt',size:12}],count:1}}
  const empty={fileListAO:{count:0,canDownload:false}}
  const {drive,calls}=driveFixture(Tianyi,'tianyi',[homes,files,folders,files,files,empty,{fileListAO:{count:0}}],
    {cookie:true})
  const [own,locked,home]=await drive.list('@spaces')
  assert.ok(!own.downloadBlocked && !home.downloadBlocked && locked.downloadBlocked)
  assert.equal((await drive.list(locked.id))[0].downloadBlocked,true)
  const [denied,open]=await drive.list(home.id)
  assert.equal(denied.downloadBlocked,true)
  assert.ok(!open.downloadBlocked)
  const [restricted]=await drive.list(denied.id)
  assert.equal(restricted.downloadBlocked,true)
  const [original]=await drive.list(open.id)
  assert.ok(!original.downloadBlocked)
  const page=await drive.list(open.id)
  assert.equal(page.length,0)
  assert.equal(familyPageDenied(page),true)
  await assert.rejects(drive.direct(original),/空间/)
  assert.equal(familyPageDenied(await drive.list(open.id)),false)
  assert.equal(calls.length,7)
})

test('a late Tianyi response cannot restore a restricted tree; sibling grants survive reordering',async()=>{
  const {Tianyi}=loadDrive(['drives/Tianyi.ts'],['Tianyi'])
  const home={familyInfoResp:[{familyId:'41'}]}
  const dirs=[{id:'42',name:'A'},{id:'43',name:'B'}]
  const listing=folderList=>({fileListAO:{folderList,count:folderList.length}})
  const files=id=>({fileListAO:{count:1,fileList:[{id,name:'text.txt',size:12}]}})
  let finish
  const pending=new Promise(resolve=>{finish=resolve})
  const restricted=listing([dirs[1],{...dirs[0],canDownload:false}])
  const {drive,calls}=driveFixture(Tianyi,'tianyi',[home,listing(dirs),files('51'),files('52'),()=>pending,
    restricted,files('51'),{fileDownloadUrl:fileUrl,fileId:'52'},listing(dirs),files('51')],{cookie:true})
  const [,root]=await drive.list('@spaces')
  const [a,b]=await drive.list(root.id)
  const [old]=await drive.list(a.id)
  const [other]=await drive.list(b.id)
  const delayed=drive.list(root.id)
  const [allowed,locked]=await drive.list(root.id)
  assert.equal(allowed.id,b.id)
  assert.ok(locked.downloadBlocked)
  finish(listing(dirs))
  await assert.rejects(delayed,/空间/)
  assert.equal((await drive.list(locked.id))[0].downloadBlocked,true)
  await assert.rejects(drive.direct(old),/空间/)
  assert.equal(await drive.direct(other),fileUrl)
  const [again]=await drive.list(root.id)
  const [fresh]=await drive.list(again.id)
  assert.notEqual(fresh.grant,old.grant)
  await assert.rejects(drive.direct(old),/空间/)
  assert.equal(calls.length,10)
})
test('Mobile switches account shape only for downloads and validates the issued parent path',async()=>{
  const {drive,calls}=mobileFixture([household,parent,child,{contentID:'doc1',downloadURL:fileUrl}])
  const [,root]=await drive.list('@spaces')
  const [dir]=await drive.list(root.id)
  const [file]=await drive.list(dir.id)
  assert.equal(file.thumbnail,'https://yun.139.com/thumb')
  assert.equal(file.bytes,1024)
  assert.equal(await drive.direct(file),fileUrl)
  assert.equal(calls[0].payload.commonAccountInfo.userDomainId,'guest-domain')
  assert.equal(calls[0].headers['mcloud-userid-flag'],'1')
  assert.equal(calls[1].payload.catalogID,'')
  assert.equal(calls[2].payload.catalogID,'dir1')
  assert.equal(calls[2].payload.cloudID,'h-1')
  assert.equal(calls[3].payload.path,'root:/main/dir1')
  assert.equal(calls[3].payload.contentID,'doc1')
  assert.equal(calls[3].headers['mcloud-userid-flag'],undefined)
  assert.deepEqual(calls[3].payload.commonAccountInfo,{accountType:1,account:'fixture-account'})
  assert.ok(calls.every(c=>c.headers['x-yun-svc-type']==='2'&&c.headers['mcloud-skey']==='fixture'))
  await verifyReadOnly(drive,calls,root,file)
})
test('Mobile blocks explicit denials on personal and household tickets even alongside a usable URL',async()=>{
  for(const family of [false,true]){
    const ticket=family?{contentID:'doc1',downloadURL:fileUrl}:{fileId:'doc1',downloadUrl:fileUrl}
    const denial=[{canDownload:false},{downloadBlocked:true},{downloadBlocked:'1'},{result:{allowDownload:0}},
      {result:{downloadBlocked:true}}]
    for(const outer of [false,true]){
      const input=family?[household,parent,child]:[]
      const start=input.length
      input.push(...denial.map(flag=>outer?ticket:{...ticket,...flag}),{...ticket,downloadBlocked:'0'})
      const {drive,calls}=mobileFixture(input,(data,i)=>outer&&i>=start?{...ok(data),...denial[i-start]}:ok(data))
      let file={id:'doc1',folder:false,name:'test.jpg',bytes:1024,download:'',spaceId:'0'}
      if(family){
        const root=(await drive.list('@spaces'))[1]
        const [dir]=await drive.list(root.id)
        file=(await drive.list(dir.id))[0]
      }
      for(const flag of denial)await assert.rejects(drive.direct(file),/不允许下载/,JSON.stringify(flag))
      assert.equal(await drive.direct(file),fileUrl)
      assert.equal(calls.length,input.length)
    }
  }
})

test('Mobile never requests a ticket for a blocked personal or household directory entry',async()=>{
  const own={fileId:'doc1',name:'test.jpg',size:'1024',type:'file'}
  for(const flag of [{downloadBlocked:true},{result:{canDownload:false}}]){
    const {drive,calls}=mobileFixture([{items:[{...own,...flag}]},household,parent,{...child,...flag}])
    const [personal]=await drive.list('0')
    const root=(await drive.list('@spaces'))[1]
    const [dir]=await drive.list(root.id)
    const [shared]=await drive.list(dir.id)
    for(const row of [personal,shared]){
      assert.equal(row.downloadBlocked,true)
      await assert.rejects(drive.direct(row),/可下载/)
    }
    assert.equal(calls.length,4)
  }
})

test('Mobile rejects a changed root, malformed path, duplicate household, and incomplete pagination',async()=>{
  for(const path of ['root:/unrelated/dir1','root:/main/../dir1','root:/main/dir1/child']){
    const {drive}=mobileFixture([household,parent,{...child,path}])
    const [,root]=await drive.list('@spaces')
    const [dir]=await drive.list(root.id)
    await assert.rejects(drive.list(dir.id),/变化/)
  }
  const duplicate={familyCloudList:[...household.familyCloudList,...household.familyCloudList]}
  await assert.rejects(mobileFixture([duplicate]).drive.list('@spaces'),/重复/)
  await assert.rejects(mobileFixture([{familyCloudList:[],totalCount:1}]).drive.list('@spaces'),/不完整/)
})

function routed(platform,replies) {
  const calls=[]
  const account={platform,cookie:true,access:platform==='tianyi'?'LOGIN_USER=session':'authorization=sample'}
  const state={calls,current:account}
  const rcp={
    Request:class {
      constructor(url,method,headers,body) {Object.assign(this,{url:new URL(url),method,headers:{...headers},body})}
    },
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},cancel(){},async fetch(req) {
        calls.push(req)
        const reply=replies.shift()
        assert.ok(reply,'unexpected API call')
        const value=typeof reply==='function'?reply():reply
        if(value.parts)for(const bytes of value.parts)req.destination(new Uint8Array(bytes).buffer)
        return {statusCode:value.http??200,headers:value.headers??{},toString:()=>JSON.stringify(value)}
      }}
    }
  }
  const hash={createHash(name){
    const value=createHash(name)
    return {update(data){value.update(new Uint8Array(data))},digest(){return value.digest('hex')}}
  }}
  const AccountStore={confirm:async login=>login===state.current,valid:login=>login===state.current}
  const {Tianyi,DriveTransport}=loadDrive(['drives/TianyiSpace.ets','drives/TianyiProbe.ets','drives/Transport.ets','drives/Tianyi.ts'],
    ['Tianyi','DriveTransport'],{hash,rcp,AccountStore,deviceInfo:{sdkApiVersion:26}})
  state.http=new DriveTransport(account)
  if(platform==='tianyi') state.drive=new Tianyi(account,state.http)
  return state
}
const auth=[{sessionKey:'fixture-session'},{accessToken:'short-lived'}]
const skyFile={id:'623463190579123491',name:'clip.mp4',bytes:1048576,folder:false,download:''}
const tooLarge={http:400,res_code:'FileTooLarge'}
const signed='https://download.example.test/video?sign=a%2bb&name=%e4%b8%ad&key=1&key=2'
const granted={fileId:skyFile.id,fileDownloadUrl:signed}
test('Tianyi uses the portal quota route, web headers and exact authorized original metadata',async()=>{
  const s=routed('tianyi',[{cloudCapacityInfo:{usedSize:1,totalSize:3}},granted])
  assert.deepEqual(await s.drive.capacity(),{used:1,total:3})
  assert.equal(s.calls[0].url.pathname,'/api/portal/getUserSizeInfo.action')
  assert.equal(s.calls[0].url.searchParams.get('needClassification'),'true')
  assert.equal(await s.drive.direct(skyFile),signed)
  const h=s.drive.downloadHeaders(signed)
  assert.match(h['User-Agent'],/Windows.*Chrome\/124\./)
  assert.deepEqual(h,{'User-Agent':h['User-Agent'],Referer:'https://cloud.189.cn/'})
  for(const bad of [{success:false},{canDownload:false},{fileId:0},{fileName:'other'}, {size:11},
      {fileSize:false},{isFolder:true},{familyId:'123'}, {shareId:'123'}]) {
    const x=routed('tianyi',[{...granted,...bad}])
    await assert.rejects(x.drive.direct(skyFile),/天翼/)
    assert.equal(x.calls.length,1)
  }
})

test('Tianyi uses the authorized H5 read only for explicit size limits; CDN requests carry no account',async()=>{
  const s=routed('tianyi',[tooLarge,...auth,granted])
  assert.equal(await s.drive.direct(skyFile),signed)
  assert.deepEqual(s.calls.map(c=>c.url.pathname),['/api/open/file/getFileDownloadUrl.action',
    '/api/portal/v2/getUserBriefInfo.action','/api/open/oauth2/getAccessTokenBySsKey.action','/open/file/getFileDownloadUrl.action'])
  assert.ok(s.calls.every(c=>c.method==='GET'&&!c.body))
  const mobile=s.calls[3]
  assert.equal(mobile.url.origin,'https://api.cloud.189.cn')
  assert.equal(mobile.url.search,'?fileId='+skyFile.id)
  assert.equal(mobile.headers.AccessToken,'short-lived')
  assert.ok(mobile.headers.Signature)
  assert.equal(mobile.headers['Sign-Type'],'1')
  assert.equal(mobile.headers.Accept,'application/json;charset=UTF-8')
  assert.equal(mobile.headers.Origin,'https://h5.cloud.189.cn')
  assert.equal(mobile.headers.Referer,'https://h5.cloud.189.cn/share.html')
  assert.match(mobile.headers['X-Request-ID'],/^[a-f0-9]{32}$/)
  assert.match(mobile.headers['User-Agent'],/Android.*Mobile/)
  assert.equal(mobile.headers.Cookie,undefined)
  const h=s.drive.downloadHeaders(signed)
  assert.deepEqual(h,{'User-Agent':mobile.headers['User-Agent'],Referer:'https://h5.cloud.189.cn/'})
})

test('Tianyi never falls back for permission, credential or identity failures, untrusted parameters or family files',async()=>{
  for(const bad of [{http:403},{http:429},{errorCode:'PermissionDenied'},{res_code:'UserNotLogin'},
      {...tooLarge,can_download:0},{...tooLarge,code:'Forbidden'}, {...tooLarge,http:403},
      {...tooLarge,fileId:'102'},{...tooLarge,fileDownloadUrl:signed}]){
    const x=routed('tianyi',[bad])
    await assert.rejects(x.drive.direct(skyFile))
    assert.equal(x.calls.length,1)
  }
  const family=routed('tianyi',[...auth,{familyInfoResp:[{familyId:'5'}]},
    {fileListAO:{count:1,fileList:[{id:'42',name:'clip.mp4',size:42}]}},tooLarge])
  const root=(await family.drive.list('@spaces'))[1]
  const [item]=await family.drive.list(root.id)
  await assert.rejects(family.drive.direct(item))
  assert.equal(family.calls.length,5)
  const forged=routed('tianyi',[])
  const base='/open/file/getFileDownloadUrl.action?fileId=1'
  for(const req of [{method:'POST'}, {body:'no'}, {location:true},
      ...['&fileId=2','&shareId=3','&type=1','&dt=1&shareId=2&x=1','&familyId=2'].map(s=>({path:base+s}))]){
    await assert.rejects(forged.http.send({method:'GET',path:base,headers:{},...req}),/无效/)
  }
  assert.equal(forged.calls.length,0)
})

test('Only an explicitly expired H5 token can be renewed once; owner changes stop before publication',async()=>{
  const expired={http:400,errorCode:'AccessTokenHasExpired'}
  for(const final of [expired,granted]){
    const x=routed('tianyi',[tooLarge,...auth,expired,auth[0],{accessToken:'new'},final])
    if(final===granted)assert.equal(await x.drive.direct(skyFile),signed)
    else await assert.rejects(x.drive.direct(skyFile),/已过期|已失效/)
    assert.equal(x.calls.length,7)
    assert.equal(x.calls[6].headers.AccessToken,'new')
    assert.notEqual(x.calls[6].headers['X-Request-ID'],x.calls[3].headers['X-Request-ID'])
    assert.equal(x.calls[6].url.href,x.calls[3].url.href)
  }
  for(const step of [1,2,3]){
    const flow=[tooLarge,...auth,granted]
    const answer=flow[step]
    flow[step]=()=>{s.current=undefined;return answer}
    const s=routed('tianyi',flow)
    await assert.rejects(s.drive.direct(skyFile),/已变更/)
    assert.equal(s.calls.length,step+1)
  }
})

test('Tianyi accepts only a verified original video after both official size refusals',async()=>{
  const normal={normal:{url:signed},transcode:{url:'https://download.example.test/low.m3u8'}}
  const prefix=new Uint8Array(512)
  prefix.set([0,0,0,24,102,116,121,112])
  const bytes={http:206,parts:[prefix.slice(0,3),prefix.slice(3)],headers:{'Content-Type':'video/mp4',
    'content-range':'bytes 0-511/'+skyFile.bytes,'Content-Length':'512'}}
  const s=routed('tianyi',[tooLarge,...auth,tooLarge,normal,bytes])
  assert.equal(await s.drive.direct(skyFile),signed)
  assert.equal(s.calls[4].url.pathname,'/api/portal/getNewVlcVideoPlayUrl.action')
  assert.equal(s.calls[4].url.searchParams.get('type'),'2')
  assert.equal(s.calls[4].url.searchParams.get('fileId'),skyFile.id)
  assert.equal(s.calls[5].url.href,signed)
  assert.equal(s.calls[5].headers.Range,'bytes=0-511')
  assert.ok(Object.keys(s.calls[5].headers).every(name=>!/cookie|token|signature|auth/i.test(name)))
  for(const bad of [{http:302},{http:403},{headers:{'Content-Range':'bytes 0-511/1111'}},
      {headers:{...bytes.headers,'Content-Type':'application/json'}},{parts:[new Uint8Array(513)]},
      {parts:[new Uint8Array(15)]},...['#EXTM3U','<html>',' {"error":'].map(text=>{
        const changed=prefix.slice();changed.set(new TextEncoder().encode(text))
        return {parts:[changed.slice(0,4),changed.slice(4)]}
      })]){
    const x=routed('tianyi',[tooLarge,...auth,tooLarge,normal,{...bytes,...bad}])
    await assert.rejects(x.drive.direct(skyFile),/大小限制|原件/)
    assert.equal(x.calls.length,6)
  }
  for(const bad of [{transcode:normal.transcode},{success:false,normal:normal.normal},{normal:{url:'http://example.org/v'}},
      {normal:{url:'https://127.0.0.1/v'}},{normal:{url:signed+'&access_token=private'}},
      {normal:{url:signed,fileId:'other'}},{normal:{url:signed,canDownload:false}}]){
    const x=routed('tianyi',[tooLarge,...auth,tooLarge,bad])
    await assert.rejects(x.drive.direct(skyFile))
    assert.equal(x.calls.length,5)
  }
  for(const patch of [{name:'file.bin'},{bytes:0},{exactBytes:false}]){
    const x=routed('tianyi',[tooLarge,...auth,tooLarge])
    await assert.rejects(x.drive.direct({...skyFile,...patch}),/大小限制/)
    assert.equal(x.calls.length,4)
  }
})
test('Tianyi chooses only an explicitly listed family and sends its token exclusively to the family API',async()=>{
  const group={familyId:'90071992547409971',remarkName:'家庭一'}
  const {drive,calls}=routed('tianyi',[...auth,{familyInfoResp:[group]},
    {fileListAO:{count:1,fileList:[{id:'4200',name:'paper.pdf',size:'42'}]}},
    {fileId:'4200',fileDownloadUrl:fileUrl}])
  await assert.rejects(drive.list('@tianyi:unverified'),/空间已变化/)
  assert.equal(calls.length,0)
  const [,root]=await drive.list('@spaces')
  assert.equal(root.name,'家庭一')
  const [file]=await drive.list(root.id)
  assert.equal(await drive.direct(file),fileUrl)
  assert.equal(calls.length,5)
  assert.equal(calls[0].url.pathname,'/api/portal/v2/getUserBriefInfo.action')
  assert.equal(calls[1].url.pathname,'/api/open/oauth2/getAccessTokenBySsKey.action')
  assert.equal(calls[1].url.searchParams.get('sessionKey'),'fixture-session')
  assert.ok(calls.slice(0,2).every(c=>c.url.origin==='https://cloud.189.cn'&&c.headers.Cookie==='LOGIN_USER=session'))
  assert.ok(calls.slice(2).every(c=>c.method==='GET'&&c.url.origin==='https://api.cloud.189.cn'&&
    !c.headers.Cookie&&!c.headers.Authorization&&c.headers.AccessToken==='short-lived'&&c.headers.Signature))
  assert.equal(calls[3].url.searchParams.get('folderId'),'')
  assert.equal(calls[3].url.searchParams.get('familyId'),group.familyId)
  assert.equal(calls[4].url.searchParams.get('fileId'),'4200')
  assert.equal(calls[4].url.searchParams.get('familyId'),group.familyId)
  assert.equal(calls[4].url.searchParams.get('type'),'1')
  await verifyReadOnly(drive,calls,root,file)
})

test('Tianyi stops an unapproved session exchange or changed login and never forwards user cookies to the API',async()=>{
  const denied=routed('tianyi',[auth[0],{errorCode:'InvalidSessionKey'}])
  await assert.rejects(denied.drive.list('@spaces'),/已过期/)
  assert.equal(denied.calls.length,2)
  const changed=routed('tianyi',[auth[0],()=>{changed.current=undefined;return auth[1]}])
  await assert.rejects(changed.drive.list('@spaces'),/已变更/)
  assert.equal(changed.calls.length,2)
  const forged=routed('tianyi',[...auth,{familyInfoResp:[]}])
  const path='/open/family/manage/getFamilyList.action'
  await forged.http.send({method:'GET',path,headers:{cookie:'never',Cookie:'never',Authorization:'never'}})
  assert.ok(Object.keys(forged.calls[2].headers).every(k=>!/cookie|authorization/i.test(k)))
  await assert.rejects(forged.http.send({method:'POST',path,headers:{}}),/无效/)
  await assert.rejects(forged.http.send({method:'GET',path:path+'/unlisted',headers:{}}),/无效/)
  assert.equal(forged.calls.length,3)
})

test('Mobile routes only its three approved operations to the account web origin',async()=>{
  const {http,calls}=routed('c139',[ok({}),ok({}),ok({})])
  const base='/orchestration/familyCloud-rebuild/'
  const ops=['cloudManage/v1.0/queryFamilyCloud','content/v1.2/queryContentList','content/v1.0/getFileDownLoadURL']
  for(const op of ops) await http.send({method:'POST',path:base+op,headers:{},body:'{}'})
  assert.ok(calls.every(c=>c.url.origin==='https://yun.139.com'))
  await assert.rejects(http.send({method:'GET',path:base+ops[0],headers:{}}),/无效/)
  await assert.rejects(http.send({method:'POST',path:base+'content/v1.0/unlisted',headers:{}}),/无效/)
  await assert.rejects(http.send({method:'POST',path:base+ops[0]+'?extra=1',headers:{}}),/无效/)
  assert.equal(calls.length,3)
})
