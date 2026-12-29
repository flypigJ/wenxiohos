import {test} from 'node:test'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const src=['Files.ts','WebDisk.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('webview','rcp','hostOf',stripTypeScriptTypes(src,{mode:'transform'})+'\nreturn WebDisk')
function open(platform,replies) {
  const ct=platform==='ctfile'
  const state={cookie:ct?'ctfile_session=demo':'ylogin=123; phpdisk_info=sample',calls:[]}
  const Disk=load({WebCookieManager:{fetchCookie:async()=>state.cookie}},{
    Request:class{constructor(url,method,headers,body){
      Object.assign(this,{url:new URL(url),method,headers,body:ct?JSON.parse(body):Object.fromEntries(new URLSearchParams(body))})
    }},
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        state.calls.push(req)
        return {statusCode:200,toString:()=>JSON.stringify(replies.shift())}
      }}
    }
  },url=>new URL(url).hostname)
  state.drive=new Disk(platform)
  return state
}

test('CTFile default workspace, token isolation, exact object and checked asynchronous status',async()=>{
  const s=open('ctfile',[
    {token:'token',userid:'123'},
    {workspaces:[{id:2},{id:1,name:'Default',is_default:1}]},
    {results:[{fid:'d4',name:'root'},{fid:'f5',name:'file',size:900}],totalNum:2},
    {download_url:'https://example.org/item'},
    {job_id:'42'},{status:'completed',errors:[]},
    {job_id:'43'},{status:'completed',errors:[1]}
  ].map(data=>({code:200,data})))
  await s.drive.connect()
  const [dir,file]=await s.drive.list('0')
  assert.equal(dir.folder,true)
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

test('Lanzou separates file and folder IDs and preserves folder description when renamed',async()=>{
  const s=open('lanzou',[{zt:1,text:[{fol_id:'4',name:'folder'}]},
    {zt:1,text:[{id:'4',name_all:'file.zip',size:'1.5 M'}]},{zt:2},
    {zt:1,info:{des:'saved'}},{zt:1},{zt:1}])
  await s.drive.connect()
  const [dir,file]=await s.drive.list('0')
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
