// Synthetic responses only. No provider, account or file I/O beyond loading the ArkTS source.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import {createCipheriv, createDecipheriv} from 'node:crypto'

function source(files) {
  return stripTypeScriptTypes(files.map(name =>
    readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
      .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n'),{mode:'transform'})
}
const disk = new Function('woHeader','woEnvelope',source(['cloud/drives/Protocol.ts','cloud/drives/Wopan.ets'])+
  '\nreturn Wopan')(async key=>({key}),async value=>value)
// Run the account-independent share wire codec against local synthetic
// records. The native cipher API is substituted, not the request builder.
const nativeUtil={generateRandomUUID:()=> 'fixture-id', TextEncoder:class {
  encodeInto(value) { return new TextEncoder().encode(value) }
}, TextDecoder:{create:(encoding, options)=>({decodeToString:v=>new TextDecoder(encoding, options).decode(v)})}}
const cipherKit={
  CryptoMode:{ENCRYPT_MODE:'encrypt',DECRYPT_MODE:'decrypt'},
  createSymKeyGenerator(type) {
    assert.equal(type,'AES128')
    return {convertKey:async ({data})=>data}
  },
  createCipher(name) {
    assert.equal(name,'AES128|ECB|PKCS7')
    let cipher
    return {
      async init(mode,key,iv) {
        assert.equal(iv,null)
        cipher=(mode==='encrypt'?createCipheriv:createDecipheriv)('aes-128-ecb',key,null)
      },
      async doFinal({data}) {return {data:Buffer.concat([cipher.update(data),cipher.final()])}}
    }
  }
}
const plane=new Function('util','crypto',source(['cloud/ShareCodec.ets'])+
  '\nreturn {planeTime, recordField}')(nativeUtil,cipherKit)
const sessions = new Function('rcp','util','AccountStore','DriveTransport','Wopan','packShare','unpackShare','woHeader',
  'planeTime','setTimeout','clearTimeout','recordField','crypto','RecordDisk',source(['core/Providers.ts','core/Links.ts','cloud/Files.ts',
    'cloud/Capabilities.ts','cloud/ContentLinks.ts','cloud/shares/ShareContent.ets','cloud/ExtraShares.ets','cloud/ShareSession.ets'])+
  '\nreturn {ShareSession,parseLinks,shareDownload}')

function open(address, responses, account) {
  const calls=[]
  const state={calls,account,timers:[]}
  const active=platform=>state.account?.platform===platform?state.account:undefined
  const accountStore={active,confirm:async login=>login===state.account}
  function next() {
    const response=responses.shift()
    assert.ok(response,'unexpected service call')
    return typeof response==='function'?response():response
  }
  const rcp={
    Request:class {
      constructor(url,method,headers,content) {
        Object.assign(this,{url:new URL(url),method,headers:{...headers},body:content?JSON.parse(content):undefined})
      }
    },
    createSession({requestConfiguration}) {
      assert.equal(requestConfiguration.transfer.autoRedirect,false)
      return {
        async fetch(req) {
          calls.push(req)
          const payload=next()
          req.destination(new TextEncoder().encode(JSON.stringify(payload)).buffer)
          return {statusCode:payload.http??200}
        },
        cancel(){},close(){}
      }
    }
  }
  class WoTransport {
    constructor(login) { this.login=login }
    async send(req) {
      assert.equal(this.login,state.account)
      assert.equal(req.path,'/wohome/dispatcher')
      const body=JSON.parse(req.body)
      calls.push({method:req.method,key:body.header.key,body:JSON.parse(body.body.param),headers:req.headers})
      return next()
    }
    close(){}
  }
  class Profile {
    constructor(login) { assert.equal(login,state.account) }
    async identify() { state.identities=(state.identities??0)+1; return '999' }
    close() {}
  }
  const api=sessions(rcp,nativeUtil,accountStore,WoTransport,disk,async s=>s,async s=>s,async()=>({key:'ShareFileDetail'}),
    plane.planeTime,(callback,ms)=>state.timers.push({callback,ms}),id=>{state.timers[id-1].cleared=true},
    plane.recordField,cipherKit,Profile)
  const [link]=api.parseLinks(address)
  assert.ok(link)
  state.mode=api.shareDownload
  state.share=new api.ShareSession(link)
  return state
}

const gy='https://www.guangyapan.com/s/example?pwd=code'
const item={id:'42',folder:false,name:'sample.zip',bytes:250,download:''}
const gyGrant={data:{accessToken:'share-grant'}}
const guangya={platform:'guangya',device:'session-device',access:'session-login'}
const cdn='https://download.example.org/file?signature=fixture'
test('Guangya requests the selected file under the share grant, with optional account at the provider only',async()=>{
  for(const account of [undefined,guangya]){
    const {calls,share}=open(gy,[gyGrant,{code:0,data:{fileId:'42',size:250,signedURL:cdn}}],account)
    const job=share.fork()
    const [row]=await job.prepareDownload('',[item],false)
    const spec=await job.direct(row)
    assert.equal(spec.url,cdn)
    assert.equal(spec.headers.Referer,'https://www.guangyapan.com/')
    assert.ok(!spec.headers.Cookie&&!spec.headers.Authorization)
    assert.deepEqual(calls.map(c=>c.url.pathname),['/userres/v1/get_share_access_token','/userres/v1/get_share_download_url'])
    assert.ok(calls.every(c=>c.url.origin==='https://api.guangyapan.com'&&c.method==='POST'))
    assert.deepEqual(calls[0].body,{shareId:'example',code:'code'})
    assert.equal(calls[0].headers.Authorization,undefined)
    assert.equal(calls[1].headers.Authorization,account?'Bearer session-login':undefined)
    assert.deepEqual(calls[1].body,{fileId:'42',accessToken:'share-grant'})
  }
})

test('Guangya has no temporary-save fallback, rejects mismatched or invalid tickets and never leaks the signed-in account',async()=>{
  const cases=[[{code:207},/转存/,false],[{code:401},/登录/,true],[{http:403},/验证/,false],
    [{signedUrl:cdn,size:123},/变化/,false],[{signedUrl:cdn,fileId:'another'},/变化/,false],
    [{url:'https://127.0.0.1/f'},/地址/,false],[{url:'https://cdn.example.org/f?access_token=secret'},/地址/,false]]
  for(const [reply,regex,needs] of cases){
    const {calls,share}=open(gy,[gyGrant,reply],guangya)
    await share.prepareDownload('',[item],false)
    await assert.rejects(share.direct(item),regex)
    assert.equal(share.loginRequired,needs)
    assert.equal(calls.length,2)
  }
  const changed=open(gy,[()=>{changed.account={...guangya};return gyGrant}],guangya)
  await changed.share.prepareDownload('',[item],false)
  await assert.rejects(changed.share.direct(item),/已变更/)
  assert.equal(changed.calls.length,1)
})

const ct='https://www.ctfile.com/d/5-2?pwd=code'
const ctFolder=[{code:200,file:{url:'/list.php?folder_id=0',folder_id:2}},
  {iTotalDisplayRecords:1,aaData:[['<input value="f42"><a href="/f/5-42-token">sample.zip</a>']]}]
const ctInfo={file_id:'f42',file_name:'sample.zip',file_size_bytes:250,file_chk:'check&grant',userid:'27',start_time:123,wait_seconds:0}
const ctReply={code:200,download_url:cdn,file_size:250}
test('CTFile resolves the actual selected child, rechecks metadata, preserves service countdown and confirms length',async()=>{
  const {share,calls}=open(ct,[...ctFolder,{code:200,file:ctInfo},ctReply])
  const rows=await share.list('')
  const job=share.fork()
  const [file]=await job.prepareDownload('',rows,false)
  assert.equal(file.bytes,0)
  const spec=await job.direct(file)
  assert.equal(spec.url,cdn)
  assert.equal(file.bytes,250)
  assert.equal(spec.headers.Referer,'https://www.ctfile.com/')
  assert.ok(calls.every(c=>c.url.origin==='https://webapi.ctfile.com'&&c.method==='GET'&&!c.headers.Cookie))
  assert.equal(calls[2].url.pathname,'/getfile.php')
  assert.equal(calls[2].url.searchParams.get('f'),'5-42-token')
  assert.equal(calls[2].url.searchParams.get('passcode'),'code')
  assert.deepEqual(Object.fromEntries(calls[3].url.searchParams),{uid:'27',fid:'42',file_chk:'check&grant',start_time:'123',wait_seconds:'0'})
})

test('CTFile stops for verification, mismatches, hostile anchors and cancelled countdowns',async()=>{
  const link='https://www.ctfile.com/f/5-42'
  for (const [reply,reason] of [[{code:423},/验证/],[{code:200,file:{...ctInfo,file_id:88}},/变化/],
    [{code:200,file:{...ctInfo,wait_seconds:301}},/稍后/]]){
    const {share,calls}=open(link,[reply])
    await share.prepareDownload('',[item],false)
    await assert.rejects(share.direct(item),reason)
    assert.equal(calls.length,1)
  }
  const unsafe=open(ct,[ctFolder[0],{aaData:[['<a href="https://external.example/f/5-42">sample.zip</a>']]}])
  await assert.rejects(unsafe.share.list(''),/完整目录/)
  assert.equal(unsafe.calls.length,2)
  const slow=open(link,[{code:200,file:{...ctInfo,wait_seconds:25}}])
  await slow.share.prepareDownload('',[item],false)
  const pending=slow.share.direct(item)
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(slow.timers[0].ms,25000)
  slow.share.cancel()
  await assert.rejects(pending,/已停止/)
  assert.equal(slow.timers[0].cleared,true)
  assert.equal(slow.calls.length,1)
})

const tianyi='https://cloud.189.cn/t/demo?pwd=AB12'
const skyLogin={platform:'tianyi',cookie:true,access:'LOGIN_USER=fixture'}
const tiPages=[{fileId:'42',isFolder:0,shareType:3},{shareId:987},
  {fileListAO:{count:1,fileList:[{id:'42',name:'sample.zip',size:250}]}}]
test('Tianyi sends dt, share ID, access code and active cookie to the official API only',async()=>{
  const missing=open(tianyi,[])
  await assert.rejects(missing.share.prepareDownload('',[item],false),/先登录/)
  assert.equal(missing.share.loginRequired,true)
  assert.equal(missing.calls.length,0)
  const {calls,share}=open(tianyi,[...tiPages,{fileDownloadUrl:'http://download.cloud.189.cn/actual?p=1&amp;q=2'}],skyLogin)
  const [selected]=await share.prepareDownload('',[item],false)
  const response=await share.direct(selected)
  assert.equal(response.url,'https://download.cloud.189.cn/actual?p=1&q=2')
  assert.equal(response.headers.Cookie,undefined)
  assert.ok(calls.every(c=>c.url.origin==='https://cloud.189.cn'&&c.method==='GET'))
  assert.ok(calls.slice(0,3).every(c=>!c.headers.Cookie?.includes('LOGIN_USER')))
  assert.equal(calls[3].url.pathname,'/api/open/file/getFileDownloadUrl.action')
  assert.equal(calls[3].url.searchParams.get('shareId'),'987')
  assert.equal(calls[3].url.searchParams.get('dt'),'1')
  assert.equal(calls[3].url.searchParams.get('fileId'),'42')
  assert.equal(calls[3].headers.Cookie,'LOGIN_USER=fixture; share_987=AB12')
})

test('Tianyi blocks account switching and separates expiry from file restrictions',async()=>{
  const changed=open(tianyi,[...tiPages],skyLogin)
  const [file]=await changed.share.prepareDownload('',[item],false)
  changed.account=undefined
  await assert.rejects(changed.share.direct(file),/已变更/)
  assert.equal(changed.calls.length,3)
  for(const [reply,expected,login] of [[{http:401},/登录已过期/,true],[{errorCode:'FileTooLarge'},/大小限制/,false],
      [{res_code:'InvalidSessionKey'},/登录已过期/,true],[{http:429},/限流/,false]]){
    const {share,calls}=open(tianyi,[...tiPages,reply],skyLogin)
    const [row]=await share.prepareDownload('',[item],false)
    await assert.rejects(share.direct(row),expected)
    assert.equal(share.loginRequired,login)
    assert.equal(calls.length,4)
  }
})

const wo='https://pan.wo.cn/?shareId=example&shareCode=pass'
const user={platform:'wopan',cookie:false,access:'ticket-fixture'}
const dispatch=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})
const woFile={id:'42',fid:'actual-fid',type:1,fileSize:250,fileName:'sample.zip'}
test('Wopan guest root, authenticated nested query and direct download use only the matching fid',async()=>{
  const root={id:'folder',type:0,name:'子目录'}
  const {calls,share}=open(wo,[dispatch([root]),dispatch({files:[woFile]}),dispatch({files:[woFile]}),
    dispatch({list:[{fid:'other',downloadUrl:'https://wrong.example/'},{fid:woFile.fid,downloadUrl:cdn}]})],user)
  const [folder]=await share.list('')
  assert.equal(calls[0].headers.Accesstoken,undefined)
  const [file]=await share.list(folder.id)
  const job=share.fork()
  const [fresh]=await job.prepareDownload(folder.id,[file],false)
  const result=await job.direct(fresh)
  assert.equal(result.url,cdn)
  assert.ok(!result.headers.Cookie&&!result.headers.Accesstoken&&!result.headers.Authorization)
  assert.deepEqual(calls.slice(1).map(c=>c.key),['QueryShareFiles','QueryShareFiles','GetDownloadUrlV2'])
  assert.equal(calls[1].body.id,'example')
  assert.equal(calls[1].body.directoryId,'folder')
  assert.deepEqual(calls[3].body.fidList,['actual-fid'])
})

test('Wopan never substitutes a share file ID when the service omits a content identifier',async()=>{
  const unauth=open(wo,[])
  await assert.rejects(unauth.share.list('folder'),/登录/)
  assert.equal(unauth.share.loginRequired,true)
  assert.equal(unauth.calls.length,0)
  const {share,calls}=open(wo,[dispatch([{...woFile,fid:''}])],user)
  const [fresh]=await share.prepareDownload('',[item],false)
  await assert.rejects(share.direct(fresh),/下载标识/)
  assert.equal(calls.length,1)
})

test('Only a provider-issued HTTPS file link is offered for a Feijipan share',async()=>{
  const base={fileType:1,fileName:'f.zip',fileSize:3}
  const link='https://cdn.feijipan.com/file?s=fixture'
  const {calls,share,mode}=open('https://www.feijipan.com/s/example',[
    {code:200,uuid:'fixture-1234'},{code:200,totalPage:1,list:[{fileList:[
      {...base,fileId:1,downloadUrl:'opaque'}, {...base,fileId:2,downloadUrl:link},
      {...base,fileId:3,downloadUrl:link,allowDownload:false},
      {...base,fileId:4,downloadUrl:'https://external.example/file'}
    ]}]}
  ])
  const files=await share.list('')
  assert.deepEqual(files.map(row=>row.download),['',link,'',''])
  assert.equal(calls.length,2)
  for(const name of ['ctfile','guangya','wopan','tianyi','feijipan']) assert.equal(mode(name),true)
  for(const name of ['pan123','c139','aliyun','pikpak','ilanzou','weiyun']) assert.equal(mode(name),false)
})

const planeShare='https://www.feijipan.com/#/s/Share123?code=a123'
const device={code:200,uuid:'fixture-guest-uuid'}
const accountPlane={platform:'feijipan',access:'fixture:alice+opaque',device:'fixture-user-uuid',subject:'999'}
const selectedPlane={id:'9876543210987654321',name:'test.bin',bytes:1536,folder:false,download:''}
const planeRow={fileType:1,fileId:selectedPlane.id,fileName:selectedPlane.name,fileSize:1.5}
const planeList=(...rows)=>({code:200,status:0,totalPage:1,list:[{fileList:rows}]})
const issued=async(url=cdn)=>({code:200,shareId:'Share123',fileId:selectedPlane.id,downloadUrl:await plane.recordField(url,true)})
const pathFolder=(id,name)=>({id,name,bytes:0,folder:true,download:''})
const planeFolder=folder=>({fileType:2,folderId:folder.id,folderName:folder.name})
const ancestor=pathFolder('41','家人')
const branch=pathFolder('52','相册')
const parentDir=pathFolder('63','旅行')
const planePath=[ancestor,branch,parentDir]
const planeRoot=planeList(planeFolder(ancestor))
const throughParent=(leaf=planeList(planeRow))=>[
  device,planeRoot,
  device,planeRoot,planeList(planeFolder(branch)),
  device,planeRoot,planeList(planeFolder(parentDir)),
  device,planeRoot,leaf
]
const visitedFolders=state=>state.calls.filter(req=>req.url.pathname==='/ws/share/list')
  .map(req=>req.url.searchParams.get('folderId'))

test('Feijipan deep selection cannot skip a disabled ancestor when opening a fresh or forked session',async()=>{
  for(const fork of [true,false]){
    const blocked=planeList({...planeFolder(ancestor),allowDownload:false})
    // A direct request for the leaf would return a valid file. It must never be sent.
    const state=open(planeShare,[device,blocked,planeList(planeRow),await issued()],accountPlane)
    const session=fork?state.share.fork():state.share
    await assert.rejects(session.prepareDownload(parentDir.id,[selectedPlane],false,planePath),/权限|未开放/)
    assert.equal(state.calls.length,2)
    assert.ok(state.calls.every(req=>!req.url.searchParams.has('folderId')&&!req.url.searchParams.has('appToken')))
    assert.equal(session.loginRequired,false)
  }
})

test('Feijipan requires a complete root-to-parent path before any child or ticket request',async()=>{
  for(const [parent,path] of [[parentDir.id,undefined],[parentDir.id,[]],[parentDir.id,[ancestor]],
    ['',planePath],[parentDir.id,[ancestor,ancestor,parentDir]],[parentDir.id,[selectedPlane,parentDir]]]){
    const state=open(planeShare,[device,planeRoot,planeList(planeRow)])
    await assert.rejects(state.share.prepareDownload(parent,[selectedPlane],false,path),/目录|分享内容/)
    assert.equal(state.calls.length,0)
  }
  const skip=open(planeShare,[device,planeRoot])
  await assert.rejects(skip.share.prepareDownload(parentDir.id,[selectedPlane],false,planePath.slice(1)),/变化/)
  assert.equal(skip.calls.length,2)
})

test('Feijipan rechecks every ancestor before using a deep preview or download, even with a cached public link',async()=>{
  const source={...planeRow,downloadUrl:'https://cdn.feijipan.com/content?sig=obsolete'}
  const state=open(planeShare,[device,planeRoot,planeList(source),...throughParent(),await issued()],accountPlane)
  const [old]=await state.share.list(parentDir.id)
  const scan=state.share.fork()
  assert.throws(()=>scan.publicDownload(old),/变化/)
  const [file]=await scan.prepareDownload(parentDir.id,[old],true,planePath)
  assert.deepEqual(visitedFolders(state),[parentDir.id,ancestor.id,branch.id,parentDir.id])
  assert.ok(state.calls.every(req=>!req.url.searchParams.has('appToken')&&req.url.pathname!=='/ws/file/download'))
  await assert.rejects(scan.direct(old),/权限/)
  assert.equal((await scan.direct(file)).url,cdn)
  assert.equal(state.calls.at(-1).url.pathname,'/ws/file/download')
  assert.equal(state.calls.at(-1).url.searchParams.get('appToken'),accountPlane.access)
})

test('Feijipan rejects a stale, forbidden, cancelled or switched middle directory without asking for deeper content',async()=>{
  const row=planeFolder(branch)
  for(const listing of [planeList(),planeList({...row,folderName:'renamed'}),planeList({...row,folderId:'53'}),
    planeList({...row,canDownload:0}),{...planeList(row),allowDownload:false},
    {...planeList(row),list:[{disableDownload:true,fileList:[row]}]}]){
    const state=open(planeShare,[device,planeRoot,device,planeRoot,listing],accountPlane)
    await assert.rejects(state.share.prepareDownload(parentDir.id,[selectedPlane],false,planePath),/变化|权限|未开放/)
    assert.deepEqual(visitedFolders(state),[ancestor.id])
    assert.equal(state.calls.length,5)
    assert.equal(state.share.loginRequired,false)
  }
  for(const cancel of [true,false]){
    const state=open(planeShare,[device,planeRoot,device,planeRoot,()=>{
      if(cancel)state.share.cancel()
      else state.account={...accountPlane,subject:'different'}
      return planeList(row)
    }],accountPlane)
    await assert.rejects(state.share.prepareDownload(parentDir.id,[selectedPlane],false,planePath),/停止|变更/)
    assert.equal(state.calls.length,5)
  }
})

test('Feijipan folder jobs keep sibling grants while denied or unlisted directories stay closed',async()=>{
  const FolderJob=new Function(source(['transfers/Folder.ts'])+'\nreturn FolderJob')()
  const sibling={...planeRow,fileId:'22',downloadUrl:'https://cdn.feijipan.com/content?sig=valid'}
  const blocked={fileType:2,folderId:'74',folderName:'locked',disableDownload:1}
  const responses=throughParent(planeList(blocked,planeRow))
  responses[7]=planeList(planeFolder(parentDir),sibling)
  const state=open(planeShare,[...responses,await issued(),device,planeRoot])
  const job=state.share.fork()
  const targets=await job.prepareDownload(branch.id,[parentDir,{...selectedPlane,id:'22'}],false,planePath.slice(0,2))
  const received=[]
  let nested
  const result=await new FolderJob().start('fixture','test',targets,dir=>job.list(dir.id),async file=>{
    if(file.id===selectedPlane.id)nested=file
    received.push((await job.direct(file)).url)
  },()=>{})
  assert.deepEqual(received,[cdn,sibling.downloadUrl])
  assert.equal(result.added,2)
  assert.equal(result.failed,1)
  assert.deepEqual(visitedFolders(state),planePath.map(dir=>dir.id))
  const count=state.calls.length
  await assert.rejects(job.list('888'),/未开放|权限/)
  assert.equal(state.calls.length,count)
  await job.list('')
  await assert.rejects(job.direct(nested),/变化/)
  await assert.rejects(job.list(parentDir.id),/变化/)
  assert.equal(state.calls.length,count+2)
})

test('Feijipan refreshes membership before requesting the original file for a guest or a bound account',async()=>{
  for(const account of [undefined,accountPlane,{...accountPlane,subject:''}]) {
    const state=open(planeShare,[device,planeList(planeRow),await issued()],account)
    const {share,calls}=state
    const [row]=await share.prepareDownload('',[selectedPlane],false)
    assert.equal(row.exactBytes,false)
    assert.equal(share.usesAccount(),!!account)
    const ticket=await share.direct(row)
    assert.equal(ticket.url,cdn)
    assert.equal(state.identities??0,account&&!account.subject?1:0)
    assert.deepEqual(calls.map(r=>[r.method,r.url.pathname]),[
      ['GET','/ws/getUuid'],['POST','/ws/recommend/list'],['GET','/ws/file/download']])
    for(const req of calls) {
      assert.equal(req.url.origin,'https://api.feijipan.com')
      assert.equal(req.headers['User-Agent'],ticket.headers['User-Agent'])
      assert.equal(req.url.searchParams.get('devVersion'),/Chrome\/([\d.]+)/.exec(req.headers['User-Agent'])[1])
      assert.equal(req.headers.Cookie,undefined)
      if(req!==calls[2]) assert.equal(req.url.searchParams.has('appToken'),false)
    }
    const q=calls[2].url.searchParams
    assert.equal(q.get('uuid'), account?.device??device.uuid)
    assert.equal(q.get('devCode'),q.get('uuid'))
    assert.equal(q.get('code'),'a123')
    assert.equal(q.get('enable'),'1')
    assert.equal(q.get('shareId'),'Share123')
    assert.equal(q.get('appToken'),account?.access??null)
    assert.equal(q.get('downloadId'),await plane.recordField(selectedPlane.id+'|'+(account?'999':''),true))
    assert.ok(q.get('auth')&&q.get('timestamp'))
    assert.doesNotMatch(JSON.stringify(ticket),/alice|uuid|Cookie|Authorization|appToken|a123/)
    share.cancel()
    await assert.rejects(share.direct(row),/已停止/)
  }
})

test('Feijipan rejects stale, denied, unlisted, spoofed and expired selections before handing out a URL',async()=>{
  for (const listing of [
    planeList(), planeList({...planeRow,fileName:'changed'}), planeList({...planeRow,fileSize:20}),
    planeList({...planeRow,allowDownload:false}), {...planeList(planeRow),canDownload:0},
    {...planeList(planeRow),list:[{disableDownload:true,fileList:[planeRow]}]},
    {...planeList(planeRow),status:1}
  ]) {
    const {share,calls}=open(planeShare,[device,listing])
    await assert.rejects(share.prepareDownload('',[selectedPlane],false),/变化|权限|提取码/)
    assert.equal(calls.length,2)
  }
  const {share,calls}=open(planeShare,[device,planeList(planeRow),device,planeList(planeRow)])
  const [row]=await share.prepareDownload('',[selectedPlane],false)
  await assert.rejects(share.direct({...row}),/权限/)
  row.name='other'
  await assert.rejects(share.direct(row),/变化/)
  row.name=selectedPlane.name
  await share.list('')
  await assert.rejects(share.direct(row),/变化/)
  assert.equal(calls.length,4)
})

test('Feijipan per-folder grants survive a nested scan, reject blocked folders and use explicit safe public URLs',async()=>{
  const child={fileType:2,folderId:'66',folderName:'sub'}
  const sibling={...planeRow,fileId:'33',downloadUrl:'https://cdn.feijipan.com/content?sig=example'}
  const {share,calls}=open(planeShare,[device,planeList(child,sibling),device,planeList(child),planeList(planeRow),await issued()])
  const [folder,top]=await share.prepareDownload('',[{folder:true,id:'66',name:'sub',bytes:0},
    {...selectedPlane,id:'33'}],false)
  const [leaf]=await share.list(folder.id)
  assert.equal((await share.direct(leaf)).url,cdn)
  assert.equal((await share.direct(top)).url,sibling.downloadUrl)
  assert.equal(calls[4].url.searchParams.get('folderId'),'66')
  assert.equal(calls.length,6)
  const denied=open(planeShare,[device,planeList({...child,disableDownload:1})])
  await assert.rejects(denied.share.prepareDownload('',[folder],false),/权限/)
  assert.equal(denied.calls.length,2)
})

test('Feijipan never follows a redirect, stale identity, bad encrypted URL or unapproved fallback',async()=>{
  for(const response of [
    {http:302}, {code:200,downloadUrl:'abc'}, {code:200,downloadUrl:cdn}, {code:200,downloadUrl:'00'.repeat(16)},
    {...await issued(),fileId:'42'}, {...await issued(),shareId:'changed'}, {...await issued(),allowDownload:false},
    await issued('http://cdn.example.org/a'),await issued('https://127.0.0.1/file'),await issued('javascript:alert(1)'),
    await issued('https://cdn.example.org/a?token=fixture%3Aalice%2Bopaque'),
    await issued('https://cdn.example.org/a?appToken=fixture'),await issued('https://www.feijipan.com/s/Share123'),
    await issued('https://cdn.example.org/a?code=a123'),await issued('https://cdn.example.org/preview/123')
  ]) {
    const {share,calls}=open(planeShare,[device,planeList(planeRow),response],accountPlane)
    const [row]=await share.prepareDownload('',[selectedPlane],false)
    await assert.rejects(share.direct(row),e=>!/https:|fixture|appToken|a123/.test(e.message))
    assert.equal(calls.length,3)
  }
  for (const account of [undefined,accountPlane]) {
    for (const response of [{http:401},{code:-2}]) {
      const {share}=open(planeShare,[device,planeList(planeRow),response],account)
      const [row]=await share.prepareDownload('',[selectedPlane],false)
      await assert.rejects(share.direct(row),/登录/)
      assert.equal(share.loginRequired,true)
    }
  }
  const valid=await issued()
  const switched=open(planeShare,[device,planeList(planeRow),()=>{switched.account=undefined; return valid}],accountPlane)
  const [row]=await switched.share.prepareDownload('',[selectedPlane],false)
  await assert.rejects(switched.share.direct(row),/变更/)
})

test('Feijipan revokes grants on a failed refresh, rejects preview URLs and redacts network errors',async()=>{
  const failed=open(planeShare,[device,planeList(planeRow),{code:500,uuid:device.uuid}])
  const [old]=await failed.share.prepareDownload('',[selectedPlane],false)
  await assert.rejects(failed.share.list(''),/官网/)
  await assert.rejects(failed.share.direct(old),/变化/)
  assert.equal(failed.calls.length,3)
  for(const url of ['https://cdn.feijipan.com/preview/ab', 'https://cdn.feijipan.com/a?code=a123',
    'https://cdn.feijipan.com/%74humbnail/100', 'https://cdn.feijipan.com/a?x-oss-process=thumb']) {
    const {share,calls}=open(planeShare,[device,planeList({...planeRow,downloadUrl:url})])
    const [row]=await share.prepareDownload('',[selectedPlane],false)
    await assert.rejects(share.direct(row),/下载地址/)
    assert.equal(calls.length,2)
  }
  const service=open(planeShare,[device,planeList(planeRow),()=>{
    throw new Error('failed https://host.example/?code=a123&appToken='+accountPlane.access)
  }],accountPlane)
  const [item]=await service.share.prepareDownload('',[selectedPlane],false)
  await assert.rejects(service.share.direct(item),e=>!/https:|appToken|fixture|a123/.test(e.message))
  assert.equal(service.calls.length,3)
})
