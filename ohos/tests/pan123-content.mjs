// Synthetic 123 responses only. The two signed addresses follow the upstream
// cloud_audit_test.dart fixture with the example CDN under the 123 allowlist.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import {driveFixture,loadDrive} from './support/drive.mjs'

const first='https://cdn.123pan.cn/start?auto_redirect=0&sign=a%2bb'
const last='https://cdn.123pan.com/final?sign=b%2fc&key=1&key=2'
const wrapper=url=>'https://yun.123pan.cn/download-v2?params='+encodeURIComponent(Buffer.from(url).toString('base64url'))
const row={FileId:42,FileName:'demo.txt',Type:0,Size:4096,Etag:'0123456789abcdef0123456789abcdef',S3KeyFlag:'s'}
const next=url=>({statusCode:200,body:JSON.stringify({code:0,data:{redirect_url:url}})})
const file={statusCode:206,body:'x'.repeat(4096),headers:{'Content-Range':'bytes 0-4095/4096'}}
const read=path=>readFileSync(new URL('../entry/src/main/ets/'+path,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const reader=rcp=>new Function('rcp',stripTypeScriptTypes(read('media/OnlineReader.ets'),{mode:'transform'})+
  '\nreturn OnlineReader')(rcp)

function fixture(responses,rows=[row],download=wrapper(first),sdkApiVersion=26) {
  const requests=[],sessions=[]
  const rcp={Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
    createSession(config){
      const session={config,closed:false,cancelled:false,cancel(){this.cancelled=true},close(){this.closed=true},
        async fetch(request){
          requests.push(request)
          const reply=await responses.shift()
          assert.ok(reply,'unexpected request')
          const events=config.requestConfiguration.tracing?.httpEventsHandler
          events?.onStatusCodeReceive?.(reply.statusCode)
          events?.onHeaderReceive?.(reply.headers??{})
          const bytes=new TextEncoder().encode(reply.body??'')
          request.destination(bytes.slice(0,17).buffer)
          request.destination(bytes.slice(17).buffer)
          if (this.cancelled && reply.rejectOnCancel) throw Error('cancelled')
          return {statusCode:reply.statusCode,headers:reply.headers??{}}
        }}
      sessions.push(session)
      return session
    }}
  const {Pan123}=loadDrive(['Pan123Content.ets','drives/Pan123.ets'],['Pan123'],{rcp,deviceInfo:{sdkApiVersion}})
  const {drive,calls}=driveFixture(Pan123,'pan123',[{code:0,data:{InfoList:rows}},
    typeof download==='string'?{code:0,data:{DownloadUrl:download}}:download,{code:0}])
  return {drive,calls,requests,sessions,rcp}
}

test('123 personal download follows the JSON handoff, then OnlineReader gets the actual 4096 bytes',async()=>{
  const {drive,calls,requests,sessions,rcp}=fixture([next(last),file,file])
  const [item]=await drive.list('0')
  const url=await drive.direct(item)
  const headers=drive.downloadHeaders(url)
  const OnlineReader=reader(rcp)
  const preview=new OnlineReader(url,headers,true)
  const result=await preview.read(4096,4096,0)
  preview.close()
  assert.equal(result.total,4096)
  assert.equal(new TextDecoder().decode(result.data),file.body)
  assert.equal(calls[1].url.pathname,'/api/file/download_info')
  assert.equal(calls[1].payload.fileId,42)
  assert.equal(url,last)
  assert.deepEqual(requests.map(r=>r.url),[first,last,last])
  assert.equal(headers.Referer,'https://yun.123pan.cn/')
  assert.match(headers['User-Agent'],/Chrome\/127\./)
  assert.deepEqual(Object.keys(headers).sort(),['Referer','User-Agent'])
  for (const req of requests) {
    assert.equal(req.method,'GET')
    assert.deepEqual(Object.keys(req.headers).sort(),['Accept-Encoding','Range','Referer','User-Agent'])
    assert.equal(req.headers.Referer,headers.Referer)
    assert.equal(req.headers['Accept-Encoding'],'identity')
  }
  assert.deepEqual(requests.slice(0,2).map(r=>r.headers.Range),['bytes=0-8191','bytes=0-8191'])
  assert.ok(sessions.every(s=>s.closed && s.config.requestConfiguration.transfer.autoRedirect===false && !s.config.cookies))
})

test('123 file and directory metadata use distinct keys even when their IDs collide',async()=>{
  const folder={FileId:42,FileName:'sub',Type:1,S3KeyFlag:'dir',Etag:'dir-tag'}
  for (const rows of [[folder,row],[row,folder]]) {
    const {drive,calls}=fixture([next(last),file],rows)
    const listed=await drive.list('0')
    const selected=listed.find(f=>!f.folder)
    const directory=listed.find(f=>f.folder)
    await assert.rejects(drive.direct(directory))
    assert.equal(await drive.direct(selected),last)
    assert.equal(calls[1].payload.s3keyFlag,'s')
    assert.equal(calls[1].payload.etag,row.Etag)
    await drive.change([directory])
    assert.equal(calls[2].payload.fileTrashInfoList[0].S3KeyFlag,'dir')
  }
})

test('123 handles absolute HTTPS redirects, preserving raw signed URLs while rejecting cycles and excess hops',async()=>{
  const middle='https://d.123pan.cn/next?sig=A%2fb&key=a&key=b'
  const redirect={statusCode:302,headers:{Location:[middle]}}
  const {drive,requests}=fixture([redirect,next(last),file])
  assert.equal(await drive.direct((await drive.list('0'))[0]),last)
  assert.deepEqual(requests.map(r=>r.url),[first,middle,last])
  for (const chain of [[next(first)],[redirect,next(first)],Array.from({length:5},(_,i)=>next(last+'&n='+i))]) {
    const count=chain.length
    const test=fixture(chain)
    await assert.rejects(test.drive.direct((await test.drive.list('0'))[0]),/地址|跳转/)
    assert.equal(test.requests.length,count)
  }
})

test('123 rejects untrusted first stations, wrappers, non-originals and unsafe handoffs without leaking a signed address',async()=>{
  const unsafe=['http://cdn.123pan.cn/file','https://cdn.123pan.cn.evil.invalid/f','https://user@cdn.123pan.cn/f',
    'https://cdn.123pan.cn:8443/f','https://127.0.0.1/f','https://cdn.123pan.cn/f#other',
    'https://cdn.123pan.cn/f?access_token=demo','https://cdn.123pan.cn/f?loginUuid=demo',
    'https://cdn.123pan.cn/thumbnail/f','https://cdn.123pan.cn/f_70_70','https://user.123pan.cn/login']
  const clean=err=>!/(?:https?|access_token|loginUuid|sig=|sign=)/i.test(err.message)
  for(const url of [...unsafe.map(wrapper),wrapper(first)+'&params=again',
    wrapper(first).replace('yun.123pan.cn','external.example'),'https://yun.123pan.cn/download-v2?params=invalid']){
    const {drive,requests}=fixture([], [row],url)
    await assert.rejects(drive.direct((await drive.list('0'))[0]),clean)
    assert.equal(requests.length,0)
  }
  for(const reply of [...unsafe.map(next),{statusCode:307,headers:{Location:unsafe[1]}},
    {statusCode:301,headers:{location:[first,last]}},{statusCode:302,headers:{location:'/new'}},
    {statusCode:403,body:next(last).body},{statusCode:200,body:'not a file'},
    ...[{code:403},{code:0,CanDownload:false},{code:0,success:false}].map(obj=>({
      statusCode:200,body:JSON.stringify({...obj,data:{redirect_url:last}})})),
    {statusCode:200,body:JSON.stringify({code:0,data:{redirect_url:last,can_download:false}})},
    {...file,headers:{'Content-Range':'bytes 0-4095/4097'}},
    {...next(last),headers:{'Content-Disposition':'attachment; filename=demo.txt'}}]){
    const {drive,requests}=fixture([reply])
    await assert.rejects(drive.direct((await drive.list('0'))[0]),clean)
    assert.equal(requests.length,1)
  }
})

test('an ordinary JSON file is data, even if it happens to look like a 123 redirect',async()=>{
  for(const body of ['{"answer":123}',next(last).body]){
    const file={...row,FileName:'demo.json',Size:Buffer.byteLength(body)}
    const {drive,requests}=fixture([{statusCode:200,body,headers:{'content-type':'application/json'}}],[file])
    assert.equal(await drive.direct((await drive.list('0'))[0]),first)
    assert.equal(requests.length,1)
  }
})

test('non-range 200 stops after the peek limit and needs a confirmed original length, status and content type',async()=>{
  const original={...row,Size:32768}
  const response={statusCode:200,body:'a'.repeat(9000),headers:{'Content-Length':'32768'},rejectOnCancel:true}
  for (const [reply,api,valid] of [
    [response,26,true],[{...response,rejectOnCancel:false},18,true],[response,18,false],
    [{...response,statusCode:403},26,false],[{...response,headers:{}},26,false],
    [{...response,headers:{'Content-Length':'32769'}},26,false],
    ...['text/html','application/json','application/problem+json'].map(type=>
      [{...response,headers:{...response.headers,'Content-Type':type}},26,false])
  ]){
    const {drive,sessions}=fixture([reply],[original],wrapper(first),api)
    const attempt=drive.direct((await drive.list('0'))[0])
    if(valid) assert.equal(await attempt,first)
    else await assert.rejects(attempt,/地址/)
    assert.equal(sessions.length,1)
    assert.ok(sessions[0].cancelled && sessions[0].closed)
  }
})

test('closing a 123 reader stops an in-flight handoff and ignores its late destination',async()=>{
  let settle
  const {drive,requests,sessions}=fixture([new Promise(resolve=>{settle=resolve})])
  const attempt=drive.direct((await drive.list('0'))[0])
  await new Promise(resolve=>setImmediate(resolve))
  drive.close()
  settle(next(last))
  await assert.rejects(attempt,/已停止/)
  assert.equal(requests.length,1)
  assert.ok(sessions[0].cancelled && sessions[0].closed)
})

test('only explicit 123 account expiry codes request login, not file permission failures or throttling',async()=>{
  const classifier=read('cloud/DriveLogin.ets').match(/  static expired\([^]*?\n  }/)[0]
  const expired=new Function(stripTypeScriptTypes('class Login {\n'+classifier+'\n}',{mode:'transform'})+
    '\nreturn Login.expired')()
  for (const code of [401,'401',20101,'20101',403,'403',429,100011,4010,' 401',undefined]) {
    const {drive,requests}=fixture([],[row],{code,data:{DownloadUrl:first}})
    await assert.rejects(drive.direct((await drive.list('0'))[0]),err=>
      expired(err)===['401','20101'].includes(String(code)))
    assert.equal(requests.length,0)
  }
  const {drive}=fixture([{statusCode:401,body:'access denied'}])
  await assert.rejects(drive.direct((await drive.list('0'))[0]),err=>!expired(err))
})

test('123 explicit download denials remain binding across pages, a copied selection and the download endpoint',async()=>{
  for (const level of ['row','page','list','api','data']) {
    const denied={CanDownload:false}
    const listed=level==='row'?{...row,...denied}:row
    const data={DownloadUrl:first,...(level==='data'?denied:{})}
    const {drive,requests,calls}=fixture([file],[listed],{code:0,data,...(level==='api'?denied:{})})
    if (level==='page' || level==='list') {
      const pages=[{code:0,data:{InfoList:[row],Next:'2'}},
        {code:0,data:{InfoList:[],...(level==='page'?denied:{})},...(level==='list'?denied:{})}]
      drive.http.send=async()=>pages.shift()
    }
    const [item]=await drive.list('0')
    assert.equal(!!item.downloadBlocked,['row','list','page'].includes(level))
    await assert.rejects(drive.direct({...item,downloadBlocked:false}),/不允许下载/)
    assert.equal(requests.length,0)
    if (level==='row') assert.equal(calls.length,1)
  }
})

test('123 rejects failed or mismatched original-ticket replies before contacting the content server',async()=>{
  for(const patch of [{success:false},{error:'denied'},{code:403},{FileId:50},{fileId:'other'},
    {FileName:'another.txt'},{Size:12},{Etag:'changed'},{Type:1}]) {
    const {drive,requests}=fixture([file],[row],{code:0,data:{DownloadUrl:first,...patch}})
    await assert.rejects(drive.direct((await drive.list('0'))[0]))
    assert.equal(requests.length,0)
  }
})
