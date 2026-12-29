import { test } from 'node:test'
import assert from 'node:assert/strict'
import { loadDrive } from './support/drive.mjs'

const root='/drive/v1/share'
const official='https://api-pan.xunlei.com'
const file=(id,extra={})=>({id,name:'example.bin',kind:'drive#file',size:'5',...extra})
const dir=(id)=>({id,name:'folder',kind:'drive#folder'})
const link=(url='https://pan.xunlei.com/s/Ab_C-d?channel=x&pwd=a2b3')=>({url,platform:'xunlei',code:''})
const fixtureUser=()=>({platform:'xunlei',access:'synthetic-account',client:'synthetic-app',device:'synthetic-device',
  subject:'test',cookie:false})

function fixture(replies=[],account=fixtureUser(),input=link()) {
  const state={account,calls:[],cancelled:0}
  const AccountStore={active:platform=>{assert.equal(platform,'xunlei');return state.account||undefined},
    valid:login=>login===state.account,confirm:async login=>login===state.account}
  const rcp={
    Request:class{
      constructor(url,method,headers){Object.assign(this,{url:new URL(url),method,headers})}
    },
    createSession(settings){
      assert.equal(settings.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},cancel(){state.cancelled++},async fetch(req) {
        state.calls.push(req)
        const next=replies.shift()
        assert.ok(next,'unexpected request')
        const data=typeof next==='function'?await next(req):next
        const text=typeof data==='string'?data:JSON.stringify(data)
        if(req.destination) req.destination(new TextEncoder().encode(text).buffer)
        return {statusCode:data.http??200,toString:()=>text,headers:{}}
      }}
    }
  }
  const {XunleiShare}=loadDrive(['drives/Transport.ets','shares/XunleiShare.ets'],['XunleiShare'],{rcp,AccountStore})
  state.session=new XunleiShare(input)
  state.share=raw=>{
    const {ShareSession,parseLinks}=loadDrive(['../core/Providers.ts','../core/Links.ts','Capabilities.ts','ShareSession.ets'],
      ['ShareSession','parseLinks'],{XunleiShare})
    return new ShareSession(parseLinks(raw)[0])
  }
  return state
}

test('authenticated root and child pages carry only share-scoped parameters; an owner-only parent is never queried',async()=>{
  const original=file('1234567890123456789',{parent_id:'owner-private',thumbnail_link:'https://img.xunlei.com/p.jpg'})
  const q=fixture([
    {data:{share_id:'Ab_C-d',share_status:'OK',pass_code_token:'grant +/=',files:[dir('child'),original],next_page_token:'a/+='}},
    {files:[original,file('other')]},
    {files:[dir('nested')],next_page_token:'next'},
    {files:[file('e')]},
    {files:[file('f')]}
  ])
  const rows=await q.session.list('')
  assert.deepEqual(rows.map(row=>row.id),['child','1234567890123456789','other'])
  assert.equal(rows[1].thumbnail,'https://img.xunlei.com/p.jpg')
  assert.doesNotMatch(JSON.stringify(rows),/owner-private|grant|synthetic-account|a2b3/)
  assert.equal((await q.session.list('child')).length,2)
  await q.session.fork().list('nested')
  assert.equal(q.calls.length,5)
  assert.deepEqual(q.calls.map(req=>req.url.searchParams.get('page_token')),['','a/+=','','next',''])
  for(const [index,req] of q.calls.entries()) {
    const {url,headers,method}=req
    assert.equal(method,'GET')
    assert.equal(url.origin,official)
    assert.equal(headers.Authorization,'Bearer synthetic-account')
    assert.equal(headers['X-Client-Id'],'synthetic-app')
    assert.equal(url.searchParams.get('limit'),'100')
    assert.equal(url.searchParams.get('share_id'),'Ab_C-d')
    assert.equal(url.searchParams.has('channel'),false)
    assert.equal(url.pathname,index<2?root:root+'/detail')
    assert.equal(url.searchParams.get('pass_code'),index<2?'a2b3':null)
    assert.equal(url.searchParams.get('pass_code_token'),index<2?null:'grant +/=')
    assert.equal(url.searchParams.get('parent_id'),[null,null,'child','child','nested'][index])
  }
})

test('a fresh nested panel gets its pass grant from the root, while a switched account invalidates a fork',async()=>{
  const q=fixture([{files:[dir('folder')],pass_code_token:'grant'},{files:[]}])
  await q.session.list('folder')
  assert.equal(q.calls[1].url.searchParams.get('pass_code_token'),'grant')
  const copy=q.session.fork()
  q.account=fixtureUser()
  await assert.rejects(copy.list('folder'),/登录状态已变更/)
  assert.equal(q.calls.length,2)
})

test('guest can use a public list or be asked to sign in; an offered HTTPS link never inherits account credentials',async()=>{
  const offered='https://dl.xunlei.com/blob?expires=1'
  const f=file('document',{links:{'application/octet-stream':{url:offered}}})
  const guest=fixture([{files:[f]}],null,link('https://xunlei.com/s/abc'))
  const rows=await guest.session.list('')
  assert.equal(guest.calls[0].headers.Authorization,undefined)
  assert.equal((await guest.session.direct(rows[0])).url,offered)
  const auth=fixture([{http:401},{files:[f]}],null)
  await assert.rejects(auth.session.list(''),/登录/)
  assert.equal(auth.session.loginRequired,true)
  auth.account=fixtureUser()
  const current=await auth.session.prepareDownload('',rows,true)
  assert.equal(auth.session.loginRequired,false)
  const answer=await auth.session.direct(current[0])
  assert.equal(answer.url,offered)
  assert.deepEqual(answer.headers,{Referer:'https://pan.xunlei.com/'})
  await assert.rejects(auth.session.direct({...current[0],download:'https://dl.xunlei.com/other'}),/变化/)
  await assert.rejects(auth.session.direct({...current[0],bytes:99}),/变化/)
})

test('only provider-supplied links are usable, with no restore, mutation or unverified personal-file call',async()=>{
  const rows=['','http://dl.xunlei.com/x','https://xunlei.com.invalid/x','https://dl.xunlei.com/a?access_token=hidden',
    'https://dl.xunlei.com/a?pass_code_token=k','https://user@dl.xunlei.com/a'].map((url,i)=>file('p'+i,{web_content_link:url}))
  const q=fixture([{files:rows}])
  for(const row of await q.session.list('')){
    assert.equal(row.download,'')
    await assert.rejects(q.session.direct(row),/未提供直链/)
    assert.equal(q.session.loginRequired,false)
  }
  assert.deepEqual(q.calls.map(r=>[r.method,r.url.pathname]),[['GET',root]])
  const hidden=fixture([{files:[file('a')]}],null)
  const [item]=await hidden.session.list('')
  await assert.rejects(hidden.session.direct(item),/登录/)
  assert.equal(hidden.session.loginRequired,true)
})

test('bad codes, invalid shares, verification and permission failures remain distinct from expired login',async()=>{
  for(const [reply,pattern,login] of [
    [{share_status:'PASS_CODE_NEED'},/提取码/,false],[{share_status:'PASS_CODE_ERROR'},/提取码错误/,false],
    [{error_code:0,data:{error_code:1004,files:[]}},/提取码/,false],
    [{share_status:'EXPIRED'},/失效/,false],[{error:'captcha_required'},/安全验证/,false],
    [{http:403},/核对权限/,false],[{http:429},/频繁/,false],
    [{http:401},/登录已过期/,true],[{error:'unauthenticated'},/登录已过期/,true]
  ]) {
    const q=fixture([reply])
    await assert.rejects(q.session.list(''),pattern)
    assert.equal(q.session.loginRequired,login)
    assert.equal(q.calls.length,1)
  }
})

test('malformed origins, IDs, pagination cycles and changes in identity or size cannot become downloadable',async()=>{
  for (const uri of ['https://pan.xunlei.com.invalid/s/a','https://xunlei.com@s.invalid/s/a',
    'https://xunlei.com/s/a/../../files','https://xunlei.com/s/bad%2Fid','https://pan.xunlei.com/s/']) {
    const q=fixture([],null,link(uri))
    await assert.rejects(q.session.list(''),/分享地址/)
    assert.equal(q.calls.length,0)
  }
  for(const replies of [[{files:[file('bad?id')]}],[{files:[file('a',{size:'-8'})]}],
    [{share_id:'different',files:[]}],[{files:[file('a'),dir('a')]}],
    [{share_id:'different',data:{share_id:'Ab_C-d',files:[]}}],[{files:[file('a',{share_id:'different'})]}],
    [{files:[file('a')],next_page_token:'repeat'},{files:[],next_page_token:'repeat'}]]){
    await assert.rejects(fixture(replies).session.list(''))
  }
  for(const changed of [file('new'),file('old',{size:'3'}),file('old',{name:'changed'})]) {
    const q=fixture([{files:[file('old')]},{files:[changed]}])
    const rows=await q.session.list('')
    await assert.rejects(q.session.fork().prepareDownload('',rows,false),/变化/)
    assert.equal(q.calls.length,2)
  }
})

test('ShareSession dispatch preserves the selected account, share grant, login hints and cancellation',async()=>{
  const direct='https://dl.xunlei.com/a'
  const row=file('a',{web_content_link:direct})
  let pending
  const q=fixture([
    {share_id:'Sample',files:[dir('d')],pass_code_token:'root-grant'},
    {files:[row]},{files:[row]},
    ()=>{pending.cancel();return {files:[row]}}
  ])
  const main=q.share('迅雷 https://pan.xunlei.com/s/Sample 提取码：2Cbx')
  assert.equal(main.shareId,'Sample')
  const [folder]=await main.list('')
  assert.equal(q.calls[0].url.searchParams.get('pass_code'),'2Cbx')
  const scan=main.fork()
  const selected=await scan.list(folder.id)
  const [fresh]=await scan.prepareDownload(folder.id,selected,false)
  assert.equal((await scan.direct(fresh)).url,direct)
  assert.equal(main.grant(),'')
  pending=main.fork()
  await assert.rejects(pending.list(folder.id),/已停止/)
  assert.equal(q.cancelled,1)
  assert.equal(main.loginRequired,false)
  q.account=fixtureUser()
  await assert.rejects(scan.direct(fresh),/登录状态已变更/)
  await assert.rejects(main.fork().list(folder.id),/登录状态已变更/)
  assert.equal(q.calls.length,4)
  for(const r of q.calls.slice(1)) {
    assert.equal(r.url.pathname,root+'/detail')
    assert.equal(r.url.searchParams.get('pass_code_token'),'root-grant')
    assert.equal(r.url.searchParams.get('parent_id'),'d')
    assert.equal(r.url.searchParams.get('share_id'),'Sample')
  }
  const guest=fixture([{http:401},{files:[row]}],null)
  const s=guest.share('https://xunlei.com/s/Sample')
  await assert.rejects(s.list(''),/登录/)
  assert.equal(s.loginRequired,true)
  guest.account=fixtureUser()
  const [loggedIn]=await s.prepareDownload('',selected,true)
  assert.equal(s.loginRequired,false)
  assert.equal((await s.direct(loggedIn)).url,direct)
})

test('closing an open listing cancels the request and prevents later use',async()=>{
  const q=fixture([async()=>{q.session.cancel();return {files:[file('a')]}}])
  await assert.rejects(q.session.list(''),/已停止/)
  await assert.rejects(q.session.fork().list(''),/已停止/)
  assert.equal(q.cancelled,1)
  assert.equal(q.calls.length,1)
})

const binaryUrl='https://dl.xunlei.com/original?expires=1'
const offeredRow=file('f',{web_content_link:binaryUrl})

test('Xunlei explicit refusals at any layer take precedence over an offered direct link',async()=>{
  for (const replies of [
    [{can_download:false,data:{files:[offeredRow]}}],
    [{data:{disable_download:true,files:[offeredRow]}}],
    [{files:[{...offeredRow,allowDownload:false}]}],
    [{files:[offeredRow],next_page_token:'more'},{downloadable:false,files:[]}],
    [{files:[offeredRow],next_page_token:'more'},{files:[{...offeredRow,allow_download:0}]}]
  ]) {
    const q=fixture(replies,null)
    const [row]=await q.session.list('')
    assert.equal(row.download,'')
    assert.equal(row.downloadBlocked,true)
    await assert.rejects(q.session.direct(row),/权限|不允许/)
    assert.equal(q.session.loginRequired,false)
  }
  const q=fixture([{files:[file('missing'),offeredRow]}])
  const [missing,original]=await q.session.list('')
  assert.ok(!missing.downloadBlocked && !original.downloadBlocked)
  assert.equal((await q.session.direct(original)).url,binaryUrl)
})

test('Xunlei nested pages preserve ancestor refusals, revoke stale rows and never follow an owner parent',async()=>{
  const locked={...dir('folder'),can_download:false}
  const q=fixture([{files:[locked]},{files:[offeredRow]}],null)
  const [rootRow]=await q.session.list('')
  assert.equal(rootRow.downloadBlocked,true)
  const copy=q.session.fork()
  const [child]=await copy.list('folder')
  assert.equal(child.downloadBlocked,true)
  await assert.rejects(copy.direct(child),/权限|不允许/)
  const original=fixture([{files:[dir('folder')]},{files:[offeredRow]},{files:[locked]}])
  const [folder]=await original.session.list('')
  const [old]=await original.session.list('folder')
  await original.session.list('')
  await assert.rejects(original.session.direct(old),/变化|权限|不允许/)
  const changed=fixture([{files:[locked]},{files:[offeredRow]}])
  await assert.rejects(changed.session.prepareDownload('folder',[old],false,[folder]),/权限|不允许/)
  assert.equal(changed.calls.length,1)
  const lost=fixture([{files:[dir('unrelated')]},{files:[offeredRow]}])
  await assert.rejects(lost.session.prepareDownload('folder',[old],false,[folder]),/变化/)
  assert.equal(lost.calls.length,1)
})

test('Xunlei ignores thumbnails, share links, verification pages and nested URL credentials',async()=>{
  const bad=['/preview/x','/thumbnail/q','/s/link','/captcha','/verify','/login','/a?thumbnail=1',
    '/a?%70assword=private','/%2576erify','/a?access_token=secret','/a?share_token=bad']
  const rows=bad.map((part,i)=>file('id'+i,{web_content_link:'https://dl.xunlei.com'+part}))
  const q=fixture([{files:rows}])
  for (const row of await q.session.list('')) {
    assert.equal(row.download,'')
    assert.ok(!row.downloadBlocked)
    await assert.rejects(q.session.direct(row),/未提供直链/)
  }
})

test('Xunlei opens a deep breadcrumb from the real root and refuses stale restore authority',async()=>{
  const q=fixture([{files:[dir('a')],pass_code_token:'short-lived'},{files:[dir('b')]},{files:[offeredRow]}])
  const path=['a','b'].map(id=>({id,name:'folder',folder:true,bytes:0,download:''}))
  assert.throws(()=>q.session.restoreToken())
  const [file]=await q.session.list('b',path)
  assert.equal((await q.session.direct(file)).url,binaryUrl)
  assert.deepEqual(q.calls.map(r=>r.url.searchParams.get('parent_id')),[null,'a','b'])
  assert.equal(q.session.restoreToken(),'short-lived')
  q.account=fixtureUser()
  assert.throws(()=>q.session.restoreToken(),/已变更/)
  const guest=fixture([{files:[offeredRow],pass_code_token:'guest'}],null)
  await guest.session.list('')
  assert.throws(()=>guest.session.restoreToken())
})

test('Xunlei honors nested binary restrictions and preserves safe percent-escaped file names',async()=>{
  const q=fixture([{files:[
    file('denied',{links:{'application/octet-stream':{can_download:false,url:binaryUrl}}}),
    file('allowed',{web_content_link:binaryUrl+'&name=100%25.bin'})
  ]}])
  const [denied,allowed]=await q.session.list('')
  assert.equal(denied.download,'')
  assert.equal(denied.downloadBlocked,true)
  assert.equal((await q.session.direct(allowed)).url,binaryUrl+'&name=100%25.bin')
})

test('restoring Xunlei shares demands a current account and honors a denial on any ancestor',async()=>{
  for(const denied of [false,true]){
    const q=fixture([{files:[{...dir('parent'),can_restore:!denied}],pass_code_token:'one-save'},
      {files:[file('a',{can_download:false})]}])
    const session=q.share('https://pan.xunlei.com/s/Sample')
    const request=session.prepareRestore([{id:'a',name:'example.bin',folder:false,bytes:5}],
      [{id:'parent',name:'folder',folder:true,bytes:0}],()=>true)
    if(denied) await assert.rejects(request,/不允许转存/)
    else {
      const result=await request
      assert.equal(result.token,'one-save')
      assert.equal(result.items[0].downloadBlocked,true)
      assert.equal(result.parent,'parent')
    }
  }
})
