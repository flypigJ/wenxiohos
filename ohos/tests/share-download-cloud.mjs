// Synthetic responses only. No provider, account or file I/O beyond loading the ArkTS source.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

function source(files) {
  return stripTypeScriptTypes(files.map(name =>
    readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
      .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n'),{mode:'transform'})
}
const disk = new Function('woHeader','woEnvelope',source(['cloud/drives/Protocol.ts','cloud/drives/Wopan.ets'])+
  '\nreturn Wopan')(async key=>({key}),async value=>value)
const sessions = new Function('rcp','util','AccountStore','DriveTransport','Wopan','packShare','unpackShare','woHeader',
  'planeTime','setTimeout','clearTimeout',source(['core/Providers.ts','core/Links.ts','cloud/Files.ts',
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
  const util={generateRandomUUID:()=> 'fixture-id', TextDecoder:{create:()=>({decodeToString:v=>new TextDecoder().decode(v)})}}
  const api=sessions(rcp,util,accountStore,WoTransport,disk,async s=>s,async s=>s,async()=>({key:'ShareFileDetail'}),
    async()=>'time',(callback,ms)=>state.timers.push({callback,ms}),id=>{state.timers[id-1].cleared=true})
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
  for(const name of ['ctfile','guangya','wopan','tianyi']) assert.equal(mode(name),true)
  for(const name of ['pan123','c139','aliyun','pikpak','feijipan']) assert.equal(mode(name),false)
})
