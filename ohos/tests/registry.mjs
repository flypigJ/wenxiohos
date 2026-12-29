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
    'core/Providers.ts','cloud/Capabilities.ts','cloud/AccountCookies.ets','cloud/DriveLogin.ets','cloud/drives/Session.ets',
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
    if (p.id === 'xunlei') {
      assert.equal(home.origin,'https://i.xunlei.com')
      assert.equal(home.searchParams.get('redirect_url'),'https://pan.xunlei.com/')
      assert.deepEqual(pages[p.id].sites,['https://pan.xunlei.com'])
    } else assert.ok(pages[p.id].sites.includes(home.origin),p.id)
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
    {rcp,AccountStore:{valid:()=>true,confirm:async login=>!login.cookie || login.access===cookie}})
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

test('account groups keep the registry order, search across groups, and never equate remembered accounts with active ones',async()=>{
  const {providers,DriveStatus,Presence}=load(['core/Providers.ts','cloud/AccountGroups.ts'],['providers','DriveStatus','Presence'])
  const list=new DriveStatus()
  list.reset(['quark','baidu'])
  let rows=list.groups(providers,'')
  assert.deepEqual(rows.map(r=>r.title),['待验证','未登录'])
  assert.ok(rows.every(g=>g.rows.every(p=>p.id!=='github')))
  list.update('quark',Presence.Active)
  assert.equal(list.state('quark',Date.now()+16*60000),Presence.Check)
  await list.refresh(providers, async p=>p.id==='uc'?Presence.Active:undefined)
  rows=list.groups(providers,'')
  assert.deepEqual(rows.map(r=>r.title),['已登录','待验证','未登录'])
  assert.deepEqual(rows[0].rows.map(p=>p.id),['quark','uc'])
  assert.equal(list.groups(providers,'  夸克 ')[0].title,'已登录')
  assert.equal(list.groups(providers,'baidu')[0].title,'待验证')
  assert.deepEqual(list.groups(providers,'Nonexistent'),[])
  assert.equal(rows.flatMap(g=>g.rows).length,providers.length-1)
})

test('an explicit successful refresh renews the active lifetime, while a skipped probe never renews it',async()=>{
  let now=0
  const {DriveStatus,Presence}=load(['cloud/AccountGroups.ts'],['DriveStatus','Presence'],{Date:{now:()=>now}})
  const all=[{id:'baidu'}]
  const status=new DriveStatus()
  status.update('baidu',Presence.Active)
  now=12*60000
  await status.refresh(all,async()=>Presence.Active)
  now=20*60000
  assert.equal(status.state('baidu'),Presence.Active)
  await status.refresh(all,async()=>undefined)
  now=28*60000
  assert.equal(status.state('baidu'),Presence.Check)
})

test('an earlier account check cannot undo login or restore a cleared account',async()=>{
  const {DriveStatus,Presence}=load(['cloud/AccountGroups.ts'],['DriveStatus','Presence'])
  const list=new DriveStatus()
  const all=[{id:'quark',label:'夸克'}]
  let ready
  const initial=list.refresh(all,()=>new Promise(resolve=>{ready=resolve}))
  list.update('quark',Presence.Active)
  ready(Presence.Off)
  assert.equal(await initial,false)
  assert.equal(list.groups(all,'')[0].title,'已登录')
  const old=list.refresh(all,()=>new Promise(resolve=>{ready=resolve}))
  list.reset()
  ready(Presence.Active)
  assert.equal(await old,false)
  assert.equal(list.groups(all,'')[0].title,'未登录')
})

test('directory navigation reverses for back and all ancestor breadcrumbs and stays still on refresh',()=>{
  const {changeDirection,destinationIssue}=load(['cloud/Files.ts'],['changeDirection','destinationIssue'])
  assert.equal(changeDirection(0,1),1)
  assert.equal(changeDirection(1,0),-1)
  assert.equal(changeDirection(4,1),-1)
  assert.equal(changeDirection(1,1),0)
  const space={id:'1:root',folder:true,space:true,name:'资源库'}
  assert.match(destinationIssue([{id:'1:a',name:'test'}],'a',[],[space]),/空间/)
  assert.match(destinationIssue([space],'a',[],[]),/空间/)
})

test('read-only space children cannot be selected as either end of a move',()=>{
  const {destinationIssue}=load(['cloud/Files.ts'],['destinationIssue'])
  const item={id:'regular',name:'other'}
  const folder={id:'@cloud:family',folder:true,readOnly:true}
  assert.match(destinationIssue([item],'0',[folder],[]),/浏览/)
  assert.match(destinationIssue([{...item,readOnly:true}],'p',[],[]),/浏览/)
})

test('drive layout survives a new provider, preserves status groups and never hides accounts from management',()=>{
  const {providers,DriveStatus,Presence,readLayout,arrangedDrives,moveDrive}=load(
    ['core/Providers.ts','cloud/AccountGroups.ts','cloud/DriveLayout.ts'],
    ['providers','DriveStatus','Presence','readLayout','arrangedDrives','moveDrive'])
  const ids=providers.filter(p=>p.id!=='github').map(p=>p.id)
  for (const text of ['', '{','null','[]','{"order":{},"hidden":["baidu"]}']) {
    assert.deepEqual(readLayout(providers,text),{order:ids,hidden:[]})
  }
  const raw=JSON.stringify({order:['uc','quark','baidu','uc','github','obsolete',null,{}],
    hidden:['quark','quark','github','obsolete',42]})
  const saved=readLayout(providers,raw)
  assert.deepEqual(saved.hidden,['quark'])
  assert.deepEqual(saved.order.slice(0,3),['uc','quark','baidu'])
  assert.deepEqual(new Set(saved.order),new Set(ids))
  const rows=arrangedDrives(providers,saved,true)
  assert.deepEqual(rows.map(p=>p.id),saved.order)
  const moved=moveDrive(rows,2,0)
  assert.deepEqual(moved.slice(0,3).map(p=>p.id),['baidu','uc','quark'])
  assert.deepEqual(moveDrive(moved,0,2),rows)
  assert.deepEqual(rows.map(p=>p.id),saved.order)
  for(const pair of [[-1,1],[0,rows.length],[0,1.5],[2,2]]) assert.equal(moveDrive(rows,...pair),rows)
  const layout=readLayout(providers,JSON.stringify({order:moved.map(p=>p.id),hidden:saved.hidden}))
  const visible=arrangedDrives(providers,layout,false)
  const state=new DriveStatus()
  for(const id of ['uc','quark','baidu']) state.update(id,Presence.Active)
  state.update('pan115',Presence.Check)
  assert.deepEqual(state.groups(visible,'').map(row=>row.title),['已登录','待验证','未登录'])
  assert.deepEqual(state.groups(visible,'')[0].rows.map(row=>row.id),['baidu','uc'])
  assert.equal(state.groups(visible,'夸克').length,0)
  assert.equal(state.groups(arrangedDrives(providers,layout,true),'夸克')[0].title,'已登录')
  const allHidden={order:ids,hidden:ids}
  assert.deepEqual(arrangedDrives(providers,allHidden,false),[])
  assert.equal(arrangedDrives(providers,allHidden,true).length,ids.length)
})
