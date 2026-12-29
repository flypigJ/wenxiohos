// The generated upstream registry is the source of truth for available drives.
// Ensure that links cannot silently fall through to another provider's API.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

function load(files,names,env={}) {
  const source=files.map(file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
  return new Function(...Object.keys(env),stripTypeScriptTypes(source,{mode:'transform'})+
    '\nreturn {'+names.join(',')+'}')( ...Object.values(env))
}

test('every upstream drive, except public GitHub repositories, has its own native login and management route',()=>{
  const expected={
    xunlei:'DriveV1',pikpak:'DriveV1',guangya:'Guangya',pan123:'Pan123',feijipan:'RecordDisk',ilanzou:'RecordDisk',
    tianyi:'Tianyi',c139:'Mobile',wopan:'Wopan',weiyun:'Weiyun',aliyun:'Aliyun'
  }
  const classes=Object.fromEntries([...new Set(Object.values(expected))].map(id=>[id,class {
    constructor(login,http){this.id=id;this.login=login;this.http=http}
  }]))
  const {providers,nativeManagement,checkFor,loginUrl,needsPage,createAdapter,sites,pages}=load([
    'core/Providers.ts','cloud/Capabilities.ts','cloud/DriveLogin.ets','cloud/drives/Session.ets',
    'cloud/drives/Transport.ets','cloud/drives/Factory.ets'
  ],['providers','nativeManagement','checkFor','loginUrl','needsPage','createAdapter','sites','pages'],classes)
  for(const p of providers) {
    if(p.id==='github') { assert.equal(nativeManagement(p.id),false); continue }
    assert.equal(nativeManagement(p.id),true,p.id)
    const home=new URL(loginUrl(p.id,p.home))
    assert.equal(home.protocol,'https:')
    if(!expected[p.id]) {
      assert.ok(checkFor(p.id), 'missing browser session check '+p.id)
      assert.equal(needsPage(p.id),false)
      continue
    }
    assert.ok(pages[p.id].sites.includes(home.origin),p.id)
    assert.equal(needsPage(p.id),true)
    const adapter=createAdapter({platform:p.id,access:'fixture'})
    assert.equal(adapter.id,expected[p.id])
    assert.equal(adapter.http.login.platform,p.id)
    assert.ok(sites[p.id].every(s=>new URL(s).origin===s && s.startsWith('https://')))
  }
  assert.throws(()=>createAdapter({platform:'quark'}))
  assert.equal(nativeManagement('unknown'),false)
})

test('drive transport denies external paths, redirects, stale cookie and header injection before further calls',async()=>{
  const calls=[]
  let cookie='fixture'
  let next=200
  const rcp={Request:class{
    constructor(url,method,headers){this.url=new URL(url);this.method=method;this.headers=headers}
  }, createSession(c){
    assert.equal(c.requestConfiguration.transfer.autoRedirect,false)
    return {async fetch(req){
      calls.push(req)
      return {statusCode:next,headers:{location:'https://example.org/other'},toString:()=>
        '{"id":9223372036854775810,"name":"number 9223372036854775810","bytes":12}'}
    },close(){}}
  }}
  const {DriveTransport}=load(['cloud/drives/Protocol.ts','cloud/drives/Transport.ets'],['DriveTransport'],
    {rcp,webview:{WebCookieManager:{fetchCookie:async()=>cookie}}})
  const transport=new DriveTransport({platform:'weiyun',access:cookie,cookie:true})
  const req=(path,headers={})=>({method:'POST',path,headers})
  for(const path of ['//a.com','/a/../other','/a#x','/a\\b','/a\nb','https://example.org/']) {
    await assert.rejects(transport.send(req(path)))
  }
  await assert.rejects(transport.send(req('/a',{Authorization:'x\nx'})))
  assert.equal(calls.length,0)
  const row=await transport.send(req('/a'))
  assert.equal(calls[0].url.origin,'https://www.weiyun.com')
  assert.equal(row.id,'9223372036854775810')
  assert.equal(row.bytes,12)
  assert.equal(row.name,'number 9223372036854775810')
  next=302
  await assert.rejects(transport.send(req('/a')))
  cookie='another'
  await assert.rejects(transport.send(req('/a')),/登录状态已变更/)
  assert.equal(calls.length,2)
  next=200
  const ali=new DriveTransport({platform:'aliyun',access:'test',cookie:false})
  await ali.send(req('/v2/user/get'))
  await ali.send(req('/adrive/v3/file/list'))
  assert.deepEqual(calls.slice(2).map(c=>c.url.host),['user.aliyundrive.com','api.aliyundrive.com'])
  ali.close()
  await assert.rejects(ali.send(req('/a')))
  assert.equal(calls.length,4)
})
