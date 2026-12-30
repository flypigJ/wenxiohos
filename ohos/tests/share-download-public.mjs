// Only synthetic listings, no network, credentials or personal-drive APIs.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { readFileSync } from 'node:fs'

const source = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ContentLinks.ts',
  'cloud/Pan123Content.ets','cloud/ExtraShares.ets','cloud/ShareSession.ets','cloud/Capabilities.ts','cloud/Original.ets'].map(path =>
  readFileSync(new URL('../entry/src/main/ets/'+path,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const build = new Function('rcp','util','deviceInfo',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {ShareSession,parseLinks,originalFile}')
function provider(address,...responses) {
  const calls=[]
  function respond(url,headers,body) {
    assert.ok(responses.length,'unexpected network request')
    assert.ok(!headers.Cookie && !headers.Authorization)
    calls.push({url:new URL(url),headers:{...headers},body:body && JSON.parse(body)})
    return JSON.stringify(responses.shift())
  }
  const rcp={
    Request:class {constructor(url,method,headers) {Object.assign(this,{url,method,headers})}},
    createSession:()=>({
      async fetch(req) {
        assert.equal(req.method,'GET')
        req.destination(new TextEncoder().encode(respond(req.url,req.headers)).buffer)
        return {statusCode:200}
      },close(){},cancel(){}
    })
  }
  const {ShareSession,parseLinks,originalFile}=build(rcp,{generateRandomUUID:()=>'fixture',
    TextDecoder:{create:()=>({decodeToString:buf=>new TextDecoder().decode(buf)})}},{sdkApiVersion:26})
  const session=new ShareSession(parseLinks(address)[0])
  session.read=async (address,headers,body)=>respond(address,headers,body)
  return {session,calls,originalFile}
}
const link123='https://www.123pan.com/s/Test'
const source123='https://cdn.123pan.cn/original/b.jpg?sign=short'
const row123={FileId:1,FileName:'b.jpg',Type:0,Size:4096,DownloadUrl:source123}
const list123=(items,props={})=>({code:0,data:{InfoList:items,Next:-1,...props}})
const sourceAli='https://cdn.alicloudccp.com/original/aa?signature=grant'
const rowAli={file_id:'a',name:'hello',size:11,type:'file',download_url:sourceAli}

test('123 exposes an explicit original, never thumbnails, wrapper URLs, restricted rows or account data',async()=>{
  const thumbs=['https://cdn.123pan.cn/file_24_24','https://yun.123pan.cn/image?trade_key=123pan-thumbnail']
  const denied=[...thumbs,'https://cdn.123pan.cn/file_128_128', 'https://yun.123pan.cn/download-v2?params=wrapped',
    'https://www.123pan.com/s/Test','https://cdn.123pan.cn/image?w=256','http://cdn.123pan.cn/file',
    'https://cdn.123pan.cn/file?access_token=private','https://cdn.123pan.cn.evil.invalid/original']
  const items=[row123,...denied.map((url,i)=>({...row123,FileId:i+2,DownloadUrl:url})),
    {...row123,FileId:101,CanDownload:false},{...row123,FileId:102,Type:1}]
  const {session,calls}=provider(link123,list123(items))
  const [first,...others]=await session.list('')
  assert.deepEqual(others.slice(0,2).map(f=>f.thumbnail),thumbs)
  assert.equal(others[2].thumbnail,undefined)
  assert.ok(others.every(f=>!f.download))
  assert.equal(first.thumbnail,undefined)
  const ticket=session.fork().publicDownload(first)
  assert.equal(ticket.url,source123)
  assert.equal(ticket.headers.Referer,'https://yun.123pan.cn/')
  assert.deepEqual(Object.keys(ticket.headers).sort(),['Referer','User-Agent'])
  assert.deepEqual(calls.map(c=>c.url.pathname),['/b/api/share/get'])
})

test('123 public originals follow only a verified listing and approved handoffs, without account headers',async()=>{
  const start='https://cdn.123pan.cn/start?auto_redirect=0&sign=a%2bb'
  const end='https://edge.123pan.cn/original?sign=b%2fc&key=1&key=2'
  const original={demo:'public'}
  const listed={...row123,FileName:'demo.json',DownloadUrl:start,Size:Buffer.byteLength(JSON.stringify(original))}
  for(const url of [end,'https://cdn.123pan.cn.foreign.invalid/f']){
    const {session,calls,originalFile}=provider(link123,list123([listed]),{code:0,data:{redirect_url:url}},original)
    const [item]=await session.list('')
    await assert.rejects(originalFile('pan123',{...item,download:end},session))
    assert.equal(calls.length,1)
    const pending=originalFile('pan123',item,session.fork())
    if(url===end){
      const ticket=await pending
      assert.equal(ticket.url,end)
      assert.deepEqual(Object.keys(ticket.headers).sort(),['Referer','User-Agent'])
      assert.equal(calls.length,3)
    } else {
      await assert.rejects(pending,/地址/)
      assert.equal(calls.length,2)
    }
    for(const call of calls.slice(1))assert.deepEqual(Object.keys(call.headers).sort(),
      ['Accept-Encoding','Range','Referer','User-Agent'])
  }
})

test('recursive forks retain sibling receipts and reject forged or revoked file metadata',async()=>{
  const child={...row123,FileId:2,DownloadUrl:source123+'2'}
  const {session}=provider(link123,list123([row123]),list123([child]),list123([row123],{CanDownload:false}))
  const [root]=await session.list('')
  const scan=session.fork()
  const [nested]=await scan.list('44')
  assert.equal(scan.publicDownload(nested).url,child.DownloadUrl)
  assert.equal(scan.publicDownload(root).url,source123)
  for (const change of [{id:'other'},{name:'other'},{bytes:25},{download:source123+'changed'}]) {
    assert.throws(()=>scan.publicDownload({...root,...change}),/内容已变化/)
  }
  assert.throws(()=>session.publicDownload(nested),/内容已变化/)
  assert.equal((await scan.list(''))[0].download,'')
  assert.throws(()=>scan.publicDownload(root),/内容已变化/)
  assert.equal(scan.publicDownload(nested).url,child.DownloadUrl)
  scan.cancel()
  assert.throws(()=>scan.publicDownload(nested),/已停止/)
})

test('Aliyun files require download_url, never the generic preview url, with the correct original referer',async()=>{
  const items=[rowAli,{...rowAli,file_id:'b',url:sourceAli,download_url:undefined},
    {...rowAli,file_id:'c',type:'folder'},{...rowAli,file_id:'d',can_download:false},
    {...rowAli,file_id:'e',download_url:'https://objects.invalid/file'},
    {...rowAli,file_id:'f',download_url:sourceAli+'&x-oss-process=image'}]
  const {session,calls}=provider('https://www.alipan.com/s/demo',{share_token:'fixture'},{items})
  const [first,...others]=await session.list('')
  assert.ok(others.every(file=>!file.download))
  const copy=session.fork()
  session.cancel()
  const ticket=copy.publicDownload(first)
  assert.equal(ticket.url,sourceAli)
  assert.equal(ticket.headers.Referer,'https://www.aliyundrive.com/')
  assert.deepEqual(Object.keys(ticket.headers).sort(),['Referer','User-Agent'])
  assert.deepEqual(calls.map(c=>c.url.pathname),['/v2/share_link/get_share_token','/adrive/v2/file/list_by_share'])
  assert.equal(calls[1].body.url_expire_sec,14400)
})

test('GitHub asset fallback remains anonymous and exposes no cloud credentials',async()=>{
  const url='https://github.com/example/repo/releases/download/v1/asset'
  const {session}=provider('https://github.com/example/repo/releases',{assets:[{name:'asset',browser_download_url:url}]})
  const [file]=await session.list('')
  assert.deepEqual(session.fork().publicDownload(file),{url,headers:{}})
})

test('a later page can deny previously listed originals without removing the browse rows',async()=>{
  const first=list123([row123],{Next:1})
  const {session}=provider(link123,first,list123([{...row123,FileId:2}],{DisableDownload:true}))
  assert.deepEqual((await session.list('')).map(file=>file.download),['',''])
  const ali=provider('https://www.alipan.com/s/demo',{share_token:'fixture'},{items:[rowAli],next_marker:'2'},
    {items:[{...rowAli,file_id:'b'}],downloadable:false})
  assert.deepEqual((await ali.session.list('')).map(file=>file.download),['',''])
})

test('PikPak share restrictions override a nested link and never import account credentials',async()=>{
  const file={id:'one',name:'b.jpg',kind:'drive#file',size:4096,web_content_link:'https://cdn.mypikpak.net/original/image'}
  const denied=provider('https://mypikpak.com/s/abc',{pass_code_token:'guest',allow_download:false},{files:[file]})
  assert.equal((await denied.session.list(''))[0].download,'')
  const allowed=provider('https://mypikpak.com/s/abc',{pass_code_token:'guest'},{files:[file]})
  const [row]=await allowed.session.list('')
  assert.deepEqual(allowed.session.fork().publicDownload(row),{url:file.web_content_link,headers:{}})
})
