import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

const domains = {
  xunlei:'pan.xunlei.com', pikpak:'mypikpak.com', guangya:'www.guangyapan.com',
  pan123:'yun.123pan.cn', aliyun:'www.alipan.com', ilanzou:'www.ilanzou.com',
  feijipan:'www.feijipan.com', wopan:'panservice.mail.wo.cn'
}
const {activeSession,loginUrl} = loadDrive(['AccountCookies.ets','drives/Session.ets'],['activeSession','loginUrl'])

function web(platform, local, session={}) {
  let origin='https://'+domains[platform]
  const store=data=>({getItem:key=>Object.hasOwn(data,key)?JSON.stringify(data[key]):null})
  const x={}
  x.top=x
  return {
    getUrl:()=>origin+'/drive',
    change:to=>{origin=to},
    runJavaScript: async script=>{
      const call = new Function('window','location','document','sessionStorage','localStorage','return '+script)
      return JSON.stringify(call(x,{origin},{cookie:''},store(session),store(local)))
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
    assert.equal(new URL(loginUrl(platform,'')).host,domains[platform])
    page.change('https://'+domains[platform]+'.invalid')
    assert.equal(await activeSession(platform,page),undefined)
    page.change('https://'+domains[platform]+'@example.org')
    assert.equal(await activeSession(platform,page),undefined)
    page.change('http://'+domains[platform])
    assert.equal(await activeSession(platform,page),undefined)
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
