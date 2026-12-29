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
function mobileFixture(responses) {
  const {Mobile}=loadDrive(['drives/Session.ets','drives/Mobile.ets'],['Mobile'],{crypto})
  const basic=Buffer.from('pc:fixture-account:session').toString('base64')
  return driveFixture(Mobile,'c139',responses.map(ok),{
    cookie:true,access:'authorization=Basic%20'+encodeURIComponent(basic)+'; ud_id=guest-domain; skey=fixture'
  })
}
const household={familyCloudList:[{cloudID:'h-1',cloudName:'共享空间'}],totalCount:1}
const parent={path:'root:/main',totalCount:1,cloudCatalogList:[{catalogID:'dir1',catalogName:'docs'}]}
const child={path:'root:/main/dir1',totalCount:1,cloudContentList:[{
  contentID:'doc1',contentName:'test.jpg',contentSize:'1024',thumbnailUrls:[{url:'https://yun.139.com/thumb'}]
}]}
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
        return {statusCode:value.http??200,toString:()=>JSON.stringify(value)}
      }}
    }
  }
  const hash={createHash(name){
    const value=createHash(name)
    return {update(data){value.update(new Uint8Array(data))},digest(){return value.digest('hex')}}
  }}
  const AccountStore={confirm:async login=>login===state.current,valid:login=>login===state.current}
  const {Tianyi,DriveTransport}=loadDrive(['drives/TianyiSpace.ets','drives/Transport.ets','drives/Tianyi.ts'],
    ['Tianyi','DriveTransport'],{hash,rcp,AccountStore})
  state.http=new DriveTransport(account)
  if(platform==='tianyi') state.drive=new Tianyi(account,state.http)
  return state
}
const auth=[{sessionKey:'fixture-session'},{accessToken:'short-lived'}]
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
