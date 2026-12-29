import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

const domains = {
  xunlei:'pan.xunlei.com', pikpak:'mypikpak.com', guangya:'www.guangyapan.com',
  pan123:'yun.123pan.cn', aliyun:'www.alipan.com', ilanzou:'www.ilanzou.com',
  feijipan:'www.feijipan.com', wopan:'panservice.mail.wo.cn'
}
const {activeSession,loginUrl} = loadDrive(['AccountCookies.ets','drives/Session.ets'],['activeSession','loginUrl'])

function web(platform, local, session={}, cookie='') {
  let origin='https://'+domains[platform]
  const store=data=>({getItem:key=>Object.hasOwn(data,key)?JSON.stringify(data[key]):null})
  const x={}
  x.top=x
  return {
    getUrl:()=>origin+'/drive',
    change:to=>{origin=to},
    runJavaScript: async script=>{
      const call = new Function('window','location','document','sessionStorage','localStorage','return '+script)
      return JSON.stringify(call(x,{origin},{cookie},store(session),store(local)))
    }
  }
}

test('only the current official login origin can supply a short-lived session',async()=>{
  for(const platform of Object.keys(domains)){
    const client={xunlei:'Xqp0kJBXWhwaTpB6',pikpak:'YUMx5nI8ZU8Ap8pm',guangya:'aMe-8VSlkrbQXpUR'}[platform]
    const token={access_token:'test',refresh_token:'ignored',sub:'1',device_id:'local'}
    const app={common:{appToken:'test',uuid:'local'}}
    const local=client?{current_sub:'1',['credentials_'+client+'@1']:token}:
      {token,authorToken:'Bearer test',vuex:app,'disk-pc-vuex':app}
    const page=web(platform,local)
    const result=await activeSession(platform,page)
    assert.equal(result?.access,'test',platform)
    assert(!JSON.stringify(result).includes('ignored'))
    assert.equal(new URL(loginUrl(platform,'')).host,platform==='xunlei'?'i.xunlei.com':domains[platform])
    page.change('https://'+domains[platform]+'.invalid')
    assert.equal(await activeSession(platform,page),undefined)
    page.change('https://'+domains[platform]+'@example.org')
    assert.equal(await activeSession(platform,page),undefined)
    page.change('http://'+domains[platform])
    assert.equal(await activeSession(platform,page),undefined)
  }
})

test('use official login pages and never read a Xunlei account-center session as drive credentials',async()=>{
  assert.equal(loginUrl('quark','https://pan.quark.cn/'),'https://pan.quark.cn/?fr=pc&platform=pc')
  assert.equal(loginUrl('lanzou','https://pc.woozooo.com/'),'https://pc.woozooo.com/account.php?action=login')
  assert.equal(loginUrl('pan115','https://115.com/'),'https://115.com/?cid=0&offset=0&tab=&mode=wangpan')
  const login=loginUrl('xunlei','')
  assert.equal(login,'https://i.xunlei.com/center/account/personal/login/?redirect_url=https%3A%2F%2Fpan.xunlei.com%2F')
  let queries=0
  const untrusted={getUrl:()=>login,runJavaScript:async()=>{queries++;return ''}}
  assert.equal(await activeSession('xunlei',untrusted,true),undefined)
  assert.equal(queries,0)
})

test('preserve long account IDs and the credentials of only the active PikPak user',async()=>{
  const client='YUMx5nI8ZU8Ap8pm'
  const sub='9876543210987654321'
  const token={access_token:'ok',refresh_token:'never',sub,client_id:client}
  const key='credentials_'+client+'@'+sub
  for (const record of [{[key]:token},{credentials:{data:token}}, {['credentials@'+sub]:{token}},
    {token:JSON.stringify({credentials:{data:token}})}]) {
    const p=web('pikpak',{current_sub:sub,...record,_deviceid:'header.fixture'})
    const result=await activeSession('pikpak',p,true)
    assert.equal(result?.access,'ok')
    assert.equal(result.subject,sub)
    assert.equal(result.device,'fixture')
    assert.ok(!JSON.stringify(result).includes('never'))
  }
  const raw=web('pikpak',{current_sub:sub,[key]:token},{current_sub:'other'})
  assert.equal(await activeSession('pikpak',raw,true),undefined)
})

test('only matching app and owner can supply a drive login or verification token',async()=>{
  for(const [platform,client] of [['xunlei','Xqp0kJBXWhwaTpB6'],['pikpak','YUMx5nI8ZU8Ap8pm'],['guangya','aMe-8VSlkrbQXpUR']]){
    const key='credentials_'+client
    const value={sub:'alice',access_token:'access'}
    const verified={token:'verification',expires_at:'2099-01-01T00:00:00.000Z'}
    assert.equal(await activeSession(platform,web(platform,{[key]:{...value,client_id:'other'}})),undefined)
    assert.equal(await activeSession(platform,web(platform,{[key]:{...value,clientId:'other'}})),undefined)
    for (const challenge of [{...verified,sub:'bob'},{...verified,client_id:'other'},
      {...verified,expires_at:'2000-01-01T00:00:00.000Z'}]) {
      const valid=await activeSession(platform,web(platform,{[key]:value,['captcha_'+client]:challenge}))
      assert.equal(valid?.access,'access')
      assert.equal(valid.verification,'')
    }
    const split=web(platform,{[key]:value},{['captcha_'+client]:verified})
    assert.equal((await activeSession(platform,split)).verification,'')
  }
})

test('Xunlei uses its own drive cookie and keeps a decimal sub exact',async()=>{
  const sub='90071992547409939', device='0123456789abcdef0123456789abcdef'
  const p=web('xunlei',{current_sub:sub,['credentials_Xqp0kJBXWhwaTpB6@'+sub]:{access_token:'ok',sub}},
    {},'deviceid=head.'+device+'.tail')
  assert.equal((await activeSession('xunlei',p))?.device,device)
})

test('record drives read their current Vuex token and UUID from one record, skipping incomplete state',async()=>{
  for (const platform of ['ilanzou','feijipan']) {
    const primary=platform==='ilanzou'?'disk-pc-vuex':'vuex'
    for (const key of ['disk-pc-vuex','vuex','disk-vuex']) {
      const p=web(platform,{[primary]:{common:{uuid:'stale'}},[key]:{common:{appToken:'ok',uuid:'own'}}})
      const row=await activeSession(platform,p)
      assert.equal(row?.access,'ok')
      assert.equal(row.device,'own')
    }
    const fallback=web(platform,{[primary]:{common:{uuid:'local'}}},{},'appToken=validated')
    assert.equal((await activeSession(platform,fallback))?.device,'local')
    const local=web(platform,{[primary]:{common:{appToken:'ok',uuid:'local'}}},{[primary]:{common:{uuid:'empty'}}})
    assert.equal((await activeSession(platform,local))?.access,'ok')
  }
})

test('an old token wrapper cannot assign its owner to a standalone access token',async()=>{
  for (const platform of ['wopan','aliyun']) {
    const page=web(platform,{token:{data:{user_id:'stale'}},access_token:'standalone'})
    const row=await activeSession(platform,page,true)
    assert.equal(row?.access,'standalone')
    assert.equal(row.subject,'')
    const second=web(platform,{token:{data:{access_token:'ok',user_id:'owner'}}},
      {token:{data:{user_id:'stale'}}})
    assert.equal((await activeSession(platform,second,true))?.subject,'owner')
  }
})

test('the native bridge rejects non-text or malformed session fields and legacy routes revoke the API cookie scope',async()=>{
  const page={getUrl:()=> 'https://mypikpak.com/drive/all'}
  for (const patch of [{access:123},{access:'ok\n'},{subject:'one\r\ntwo'},{device:'a\nb'},{verification:'x\u007f'}]) {
    page.runJavaScript=async()=>JSON.stringify({access:'ok',device:'device',subject:'owner',verification:'',...patch})
    assert.equal(await activeSession('pikpak',page,true),undefined)
  }
  const writes=[]
  const {forgetWeb}=loadDrive(['AccountCookies.ets'],['forgetWeb'],{webview:{WebCookieManager:{
    configCookieSync:(origin,data,priv,only)=>writes.push({origin,data,priv,only})
  },WebStorage:{deleteOrigin(){}}}})
  forgetWeb('weiyun',[])
  assert.ok(writes.some(item=>item.data.startsWith('p_skey=;') && /Path=\/webapp\/json\/;/.test(item.data)))
  assert.ok(writes.every(item=>new URL(item.origin).origin==='https://www.weiyun.com' && !item.priv && item.only))
})

test('Tianyi and Weiyun read the same API-scoped sign-in for activation, legacy checks and confirmation',async()=>{
  const calls=[]
  const pages={
    tianyi:['https://cloud.189.cn/web/main','https://cloud.189.cn/api/open/user/getUserInfoForPortal.action','LOGIN_USER=fixture'],
    weiyun:['https://www.weiyun.com/disk','https://www.weiyun.com/webapp/json/weiyunQdiskClient/DiskUserInfoGet','p_skey=fixture; p_uin=1']
  }
  for (const [platform,[home,url,cookie]] of Object.entries(pages)) {
    const {activeSession:read,cookieSignal,browserCookie}=loadDrive(['AccountCookies.ets','drives/Session.ets'],
      ['activeSession','cookieSignal','browserCookie'],{webview:{WebCookieManager:{
        fetchCookie:async(origin,isolated)=>{calls.push([origin,isolated]);return origin===url ? cookie+'; unrelated=omit' : ''}
      }}})
    const page={getUrl:()=>home}
    assert.equal((await read(platform,page,true))?.access,cookie)
    assert.equal(await cookieSignal(platform),true)
    assert.equal(await browserCookie(platform,false),cookie)
    assert.deepEqual(calls.splice(0),[[url,true],[url,false],[url,false]])
    assert.equal(await read(platform,{getUrl:()=>new URL(home).origin+'.unrelated.org/'}),undefined)
    assert.deepEqual(calls,[])
  }
})

test('a document transition or a mismatched account cannot switch the active session',async()=>{
  const p=web('xunlei',{current_sub:'1',credentials_Xqp0kJBXWhwaTpB6:{sub:'2',access_token:'wrong'}})
  assert.equal(await activeSession('xunlei',p),undefined)
  const q=web('pan123',{authorToken:'test'})
  const read=q.runJavaScript
  q.runJavaScript=async script=>{ const value=await read(script);q.change('https://other.example');return value }
  assert.equal(await activeSession('pan123',q),undefined)
  assert.equal(await activeSession('pan123',web('pan123',{authorToken:'test\r\ninvalid'})),undefined)
})

test('the cookie targets reject incomplete official sign-in data',async()=>{
  let cookie=''
  const {activeSession:check}=loadDrive(['AccountCookies.ets','drives/Session.ets'],['activeSession'],{
    webview:{WebCookieManager:{fetchCookie:async()=>cookie}}
  })
  for (const [id,site,valid] of [
    ['weiyun','www.weiyun.com','p_skey=abc; p_uin=1'],
    ['c139','yun.139.com','authorization=example'],
    ['tianyi','cloud.189.cn','COOKIE_LOGIN_USER=fixture']]){
    const page={getUrl:()=>'https://'+site+'/'}
    cookie='other=demo'
    assert.equal(await check(id,page),undefined)
    cookie=valid
    assert.equal((await check(id,page)).cookie,true)
  }
})
