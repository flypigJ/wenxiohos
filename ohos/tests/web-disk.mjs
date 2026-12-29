import {test} from 'node:test'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const src=['Files.ts','ContentLinks.ts','LanzouContent.ets','WebDisk.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('accountCookie','rcp','hostOf','util',stripTypeScriptTypes(src,{mode:'transform'})+'\nreturn WebDisk')
function open(platform,replies) {
  const ct=platform==='ctfile'
  const state={cookie:ct?'ctfile_session=demo':'ylogin=123; phpdisk_info=sample',calls:[]}
  const Disk=load(async()=>state.cookie,{
    Request:class{constructor(url,method,headers,body){
      Object.assign(this,{url:new URL(url),method,headers,body:ct?JSON.parse(body):Object.fromEntries(new URLSearchParams(body))})
    }},
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        state.calls.push(req)
        const supplied=replies.shift()
        const data=typeof supplied==='function'?supplied(req):supplied
      assert.ok(data,'unexpected request')
      if(req.destination) req.destination(new TextEncoder().encode(typeof data==='string'?data:JSON.stringify(data)).buffer)
      return {statusCode:data.http??200,headers:{},toString:()=>typeof data==='string'?data:JSON.stringify(data)}
      }}
    }
  },url=>new URL(url).hostname,{TextDecoder:{create:()=>({decodeToString:v=>new TextDecoder().decode(v)})}})
  state.drive=new Disk(platform)
  return state
}

test('CTFile default workspace, token isolation, exact object and checked asynchronous status',async()=>{
  const s=open('ctfile',[
    {token:'token',userid:'123'},
    {workspaces:[{id:2,owner_id:999,space_used:20,space_quota:30},
      {id:1,name:'Default',is_default:1,owner_id:'123',space_used:50,space_quota:100}]},
    {results:[{fid:'d4',name:'root'},{fid:'f5',name:'file',size:900}],totalNum:2},
    {download_url:'https://example.org/item'},
    {job_id:'42'},{status:'completed',errors:[]},
    {job_id:'43'},{status:'completed',errors:[1]}
  ].map(data=>({code:200,data})))
  await s.drive.connect()
  assert.equal(await s.drive.identify(),'123')
  const [dir,file]=await s.drive.list('0')
  assert.equal(dir.folder,true)
  assert.deepEqual([s.drive.used,s.drive.total],[50,100])
  assert.equal(await s.drive.direct(file),'https://example.org/item')
  await s.drive.move([file],dir.id)
  await assert.rejects(s.drive.remove([file]),/未成功/)
  assert.deepEqual(s.calls[4].body,{ids:'f5',target_folder_id:'d4',workspace_id:'1'})
  assert.ok(s.calls.every(c=>c.url.origin==='https://api.ctfile.com'))
  assert.equal(s.calls[0].headers.Cookie,s.cookie)
  assert.ok(s.calls.slice(1).every(c=>!c.headers.Cookie && c.headers.Authorization==='Bearer token'))
  s.cookie='ctfile_session=other'
  await assert.rejects(s.drive.remove([file]),/登录/)
  assert.equal(s.calls.length,8)
})

test('Lanzou uses the authenticated dashboard configuration, never the ylogin cookie or an arbitrary link',async()=>{
  const script="<script>var vei='value';var api='/doupload.php?uid=567';</script>"
  const other=script.replace('567','890')
  for(const [html,id] of [[script,'567'],[script+other,''],["<a href='/doupload.php?uid=123'>file</a>",''],
    ["<script>var uploadVei='demo';$.ajax({url:'/doupload.php?uid=473',data:{'vei':uploadVei}});</script>",'473'],
    ['<html>verify</html>','']]){
    const s=open('lanzou',[{zt:1,text:[]},{zt:1,text:[]},html])
    await s.drive.list('0')
    assert.equal(await s.drive.identify(),id)
    assert.equal(s.calls.at(-1).method,'GET')
    assert.equal(s.calls.at(-1).url.href,'https://pc.woozooo.com/mydisk.php?item=files&action=index')
  }
})

test('Lanzou separates file and folder IDs and preserves folder description when renamed',async()=>{
  const s=open('lanzou',[{zt:1,text:[{fol_id:'4',name:'folder'}]},
    {zt:1,text:[{id:'4',name_all:'file.zip',size:'1.5 M'}]},{zt:2},
    {zt:1,info:{des:'saved'}},{zt:1},{zt:1}])
  await s.drive.connect()
  const [dir,file]=await s.drive.list('0')
  assert.equal(file.exactBytes,false)
  assert.deepEqual([dir.id,file.id,file.bytes],['d:4','f:4',1572864])
  await s.drive.writeName('0','new',dir)
  await s.drive.move([file],dir.id)
  assert.ok(s.calls.every(c=>c.url.origin==='https://pc.woozooo.com' && c.url.searchParams.get('uid')==='123'))
  assert.deepEqual(s.calls.map(c=>c.body.task),['47','5','5','18','4','20'])
  assert.equal(s.calls[4].body.folder_description,'saved')
  assert.equal(s.calls[5].body.folder_id,'4')
  await assert.rejects(s.drive.list('f:4'),/标识/)
  s.drive.close()
  await assert.rejects(s.drive.remove([file]))
})

test('Lanzou uses the existing file link, sends no account cookie to its web form or CDN',async()=>{
  const page='<input type="password"><script>$.ajax({url:"/ajaxm.php?file=42",'+
    'data:{action:"downprocess",sign:"ticket"}});</script>'
  const s=open('lanzou',[
    {zt:1,info:{is_newd:'pan.lanzoui.com',f_id:'i123',pwd:'code'}},page,
    {zt:1,dom:'https://download.lanzouu.com',url:'file-ticket',inf:'file.zip'},{}
  ])
  const url=await s.drive.direct({id:'f:42',name:'file.zip',folder:false})
  assert.equal(url,'https://download.lanzouu.com/file/file-ticket')
  assert.deepEqual(s.calls[0].body,{task:'22',file_id:'42'})
  assert.equal(s.calls[0].headers.Cookie,s.cookie)
  assert.deepEqual(s.calls[2].body,{action:'downprocess',sign:'ticket',kd:'1',p:'code'})
  assert.ok(s.calls.slice(1).every(c=>!c.headers.Cookie))
  assert.deepEqual(s.drive.downloadHeaders('https://invalid.example/file'),{})
  assert.equal(s.drive.downloadHeaders(url).Referer,'https://pan.lanzoui.com/')
  s.drive.close()
  assert.deepEqual(s.drive.downloadHeaders(url),{})
})

const presenceSource=['Personal.ets','DriveLogin.ets'].map(file=>
  readFileSync(new URL('../entry/src/main/ets/cloud/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const presenceFor=new Function('WebDisk','AccountStore','accountCookie','checkFor','Presence',
  stripTypeScriptTypes(presenceSource,{mode:'transform'})+'\nreturn DriveLogin')
const presence={Off:'off',Check:'check',Active:'active'}
async function check(s,last=presence.Check) {
  const service=presenceFor(s.drive.constructor,{
    watching:()=>()=>true,legacy:()=>false,expired:()=>s.expired===true,expire:async()=>{s.expired=true}
  },async()=>s.cookie,()=>({origin:'https://pc.woozooo.com/'}),presence)
  return service.presence('lanzou',last,undefined,true)
}

test('Lanzou account state requires official, unambiguous metadata without an extra file listing',async()=>{
  const script="<script>var vei='value';var api='/doupload.php?uid=123';</script>"
  for (const [reply,expected,expired] of [
    [script,presence.Active,false], [script.replace('123','567'),presence.Check,false],
    ['<html>verify</html>',presence.Check,false], [{http:401},presence.Check,true],
    [{http:403},presence.Check,false],[{http:429},presence.Check,false],
    [()=>{throw Error('network unavailable')},presence.Check,false]
  ]) {
    const s=open('lanzou',[reply])
    assert.equal(await check(s),expected)
    assert.equal(!!s.expired,expired)
    assert.equal(s.calls.length,1)
    assert.equal(s.calls[0].method,'GET')
    assert.equal(s.calls[0].url.href,'https://pc.woozooo.com/mydisk.php?item=files&action=index')
  }
  const timeout=open('lanzou',[{http:503}])
  assert.equal(await check(timeout,presence.Active),undefined)
  assert.ok(!timeout.expired)
  const changed=open('lanzou',[()=>{changed.cookie='ylogin=567; phpdisk_info=changed';return {http:401}}])
  assert.equal(await check(changed),presence.Check)
  assert.ok(!changed.expired)
})

test('only explicit Lanzou rejection 9 expires the account; throttling and permission errors do not',async()=>{
  for(const zt of [9,'9',4,0,403,[9]]) {
    const s=open('lanzou',[{zt}])
    await assert.rejects(s.drive.list('0'),err=>/登录已过期/.test(err.message)===(zt===9||zt==='9'))
  }
})
