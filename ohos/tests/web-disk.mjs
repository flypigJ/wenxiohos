import {test} from 'node:test'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const src=['Files.ts','ContentLinks.ts','LanzouContent.ets','WebDisk.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('accountCookie','rcp','hostOf','util','AccountStore',stripTypeScriptTypes(src,{mode:'transform'})+'\nreturn WebDisk')
function open(platform,replies) {
  const ct=platform==='ctfile'
  const state={cookie:ct?'ctfile_session=demo':'ylogin=123; phpdisk_info=sample',calls:[],version:0}
  const Disk=load(async()=>state.cookie,{
    Request:class{constructor(url,method,headers,body){
      Object.assign(this,{url:new URL(url),method,headers,body:ct?JSON.parse(body):Object.fromEntries(new URLSearchParams(body))})
    }},
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        state.calls.push(req)
      const supplied=typeof replies==='function'?replies:replies.shift()
        const data=typeof supplied==='function'?supplied(req):supplied
      assert.ok(data,'unexpected request')
      if(req.destination) req.destination(new TextEncoder().encode(typeof data==='string'?data:JSON.stringify(data)).buffer)
      return {statusCode:data.http??200,headers:{},toString:()=>typeof data==='string'?data:JSON.stringify(data)}
      }}
    }
  },url=>new URL(url).hostname,{TextDecoder:{create:()=>({decodeToString:v=>new TextDecoder().decode(v)})}},
  {watching(id){assert.equal(id,platform);const snapshot=state.version;return ()=>snapshot===state.version}})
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
  await s.drive.writeName('0','renamed',file)
  await assert.rejects(s.drive.remove([file]),/未成功/)
  assert.deepEqual(s.calls[4].body,{id:'f5',name:'renamed',is_rename:1,workspace_id:'1'})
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
    {zt:1,info:{des:'saved'}},{zt:1}])
  await s.drive.connect()
  const [dir,file]=await s.drive.list('0')
  assert.equal(file.exactBytes,false)
  assert.deepEqual([dir.id,file.id,file.bytes],['d:4','f:4',1572864])
  await s.drive.writeName('0','new',dir)
  await assert.rejects(s.drive.move([file],dir.id))
  assert.ok(s.calls.every(c=>c.url.origin==='https://pc.woozooo.com' && c.url.searchParams.get('uid')==='123'))
  assert.deepEqual(s.calls.map(c=>c.body.task),['47','5','5','18','4'])
  assert.equal(s.calls[4].body.folder_description,'saved')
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

const ctOk=data=>({code:200,data})
const ctAuth=ctOk({token:'synthetic-bearer',userid:'123'})
const owned={id:'45',owner_id:'123',is_default:1,can_write:true}
const object={fid:'f7',name:'one.bin',size:7,mtime:'1770000000'}
const ctPage=(...results)=>ctOk({results,totalNum:results.length})
const ctLink='https://url69.ctfile.com/f/123-7-aab4'
const linkReply={id:'f7',url:ctLink}
const createRoute='/v4/file/share/create-individual-links'
async function ctShare({initial=object,space=owned,spaces=ctOk({workspaces:[owned]}),
  listing=ctPage(initial),reply=ctOk({share_links:[linkReply]})}={}){
  const s=open('ctfile',[ctAuth,ctOk({workspaces:[space]}),
    ctPage(initial),...(Array.isArray(spaces)?spaces:[spaces]),listing,reply])
  await s.drive.connect()
  const [item]=await s.drive.list('d4')
  s.run=(code='',change=false)=>s.drive.shareLink('d4',item,code,change)
  s.writes=()=>s.calls.filter(req=>req.url.pathname===createRoute)
  return s
}

test('CTFile resolves the default across pages, orders public then private and counts only owned quota',async()=>{
  const first=ctOk({workspaces:[
    {id:3,owner_id:'999',is_private:1,can_write:true,space_used:20,space_quota:30},
    {id:'2',owner_id:'123',is_private:0,read_only:'1',space_used:5,space_quota:12}
  ],has_more:'1',next_start:'7'})
  const last=ctOk({workspaces:[{...owned,name:'Default',is_private:1,space_used:7,space_quota:10}],has_more:'false'})
  const s=open('ctfile',[ctAuth,first,last])
  await s.drive.connect()
  assert.equal(s.drive.readSpace(),'45')
  assert.equal(s.drive.uploadSpace(),'45')
  assert.deepEqual([s.drive.used,s.drive.total],[12,22])
  const spaces=await s.drive.spaces()
  assert.ok(spaces.every(row=>row.space&&row.folder&&row.id==='@ctfile:'+row.spaceId))
  assert.deepEqual(spaces.map(row=>[row.spaceId,row.name,row.readOnly]),[
    ['45','Default',false],['2','公开空间',true],['3','私有空间',true]
  ])
  spaces[1].readOnly=false
  assert.equal((await s.drive.spaces())[1].readOnly,true)
  assert.deepEqual(s.calls.slice(1).map(req=>req.body),[{start:0,pagesize:100},{start:7,pagesize:100}])
  s.drive.close()
  await assert.rejects(s.drive.spaces())
})

test('CTFile binds every request to the selected nondefault space, including share revalidation',async()=>{
  const first=ctOk({workspaces:[{...owned,id:'1'}],has_more:true})
  const last=ctOk({workspaces:[{...owned,is_default:false}]})
  const s=open('ctfile',[ctAuth,first,last,ctPage(object),first,last,ctPage(object),ctOk({share_links:[linkReply]})])
  await s.drive.connect(false,'45')
  assert.deepEqual(s.calls[2].body,{start:1,pagesize:100})
  const [item]=await s.drive.list('0')
  assert.equal(item.spaceId,'45')
  assert.equal(await s.drive.shareLink('0',item,'',false),ctLink)
  assert.ok(s.calls.filter(r=>r.url.pathname.startsWith('/v4/file/')).every(r=>r.body.workspace_id==='45'))
})

test('CTFile preserves long space IDs and stops pending writes and old listings when changing space',async()=>{
  const id='9007199254740993'
  const page='{"code":200,"data":{"workspaces":[{"id":45,"owner_id":"123","is_private":1},'+
    '{"id":'+id+',"owner_id":"123","is_private":0}]}}'
  const s=open('ctfile',[ctAuth,page,ctPage(object),ctAuth,page,
    ctPage({...object,workspace_id:id}),ctOk({workspace_id:id,results:[],totalNum:0})])
  await s.drive.connect()
  assert.equal(s.drive.readSpace(),id)
  const [item]=await s.drive.list('0')
  const oldWrite=assert.rejects(s.drive.remove([item]),/空间/)
  await s.drive.connect(false,'45')
  await oldWrite
  assert.equal(s.drive.uploadSpace(),'45')
  assert.ok(!s.calls.some(r=>r.url.pathname.endsWith('/delete')))
  await assert.rejects(s.drive.list('0'),/刷新/)
  await assert.rejects(s.drive.list('0'),/刷新/)
  s.cookie='ctfile_session=other'
  await assert.rejects(s.drive.spaces(),/登录/)
})

test('CTFile rejects ambiguous, stalled or unavailable workspaces and clears prior write authority',async()=>{
  const page=ctOk({workspaces:[owned]})
  for(const [id,reply] of [
    ['45',[ctOk({workspaces:[owned],has_more:true}),page]],
    ['45',[ctOk({workspaces:[owned],has_more:true,next_start:0})]],
    ['45',[ctOk({workspaces:[],has_more:true,next_start:7})]],
    ['45',[ctOk({workspaces:[owned,{id:'0'}]})]],
    ['45',[ctOk({workspaces:[owned],has_more:'unknown'})]],
    ['99',[page]],['',[page]],['@ctfile:45',[page]]
  ]){
    const s=open('ctfile',[ctAuth,page,ctAuth,...reply])
    await s.drive.connect()
    await assert.rejects(s.drive.connect(false,id))
    assert.equal(s.drive.readSpace(),'')
    assert.equal(s.drive.uploadSpace(),'')
    await assert.rejects(s.drive.spaces())
    await assert.rejects(s.drive.createFolder('0','new'))
    assert.ok(!s.calls.some(req=>req.url.pathname.startsWith('/v4/file/')))
  }
})

test('CTFile permits read-only browsing but blocks all writes and stale selections before dispatch',async()=>{
  for(const restriction of [{owner_id:'999'},{read_only:'true'},{can_write:'0'},{can_write:[1]}]){
    const page=ctOk({workspaces:[owned,{...owned,id:'2',is_default:false,...restriction}]})
    const s=open('ctfile',[ctAuth,page,ctPage(object),ctAuth,page])
    await s.drive.connect(false,'2')
    const [item]=await s.drive.list('0')
    assert.equal(item.readOnly,true)
    assert.equal(s.drive.uploadSpace(),'')
    await assert.rejects(s.drive.createFolder('0','new'))
    await assert.rejects(s.drive.prepareUpload('2','0',item.name,item.bytes,'0'.repeat(32)),/space/)
    await assert.rejects(s.drive.shareLink('0',item,'',false))
    item.readOnly=false
    for(const expected of ['2','45']){
      if(expected==='45')await s.drive.connect(false,expected)
      assert.equal(s.drive.readSpace(),expected)
      await assert.rejects(s.drive.writeName('0','new',item))
      await assert.rejects(s.drive.move([item],'d4'))
      await assert.rejects(s.drive.remove([item]))
    }
    assert.equal(s.calls.length,5)
  }
})

async function ctMoving(same=false){
  const spaces=[{...owned,name:'Source'}, {...owned,id:'46',name:'Other',is_default:false},
    {...owned,id:'47',owner_id:'999'}, {...owned,id:'48',read_only:1}]
  const target=same?'45':'46', dest=same?'d6':'d4'
  const root={fid:'d4',name:'Original'},folder={fid:dest,name:'Target'}
  const files=[object,{fid:'d5',name:'collection'}]
  const rows={'45:d0':[root],'45:d4':files,'46:d0':[folder],[target+':'+dest]:[]}
  if(same)rows['45:d0'].push(folder)
  const s=open('ctfile',req=>{
    const path=req.url.pathname,body=req.body
    if(path.endsWith('/exchange-token'))return ctAuth
    if(path.endsWith('/workspace/manage/list'))return ctOk({workspaces:spaces})
    if(path.endsWith('/browse/list')){
      const key=body.workspace_id+':'+body.folder_id
      const found=rows[key]
      assert.ok(found,key)
      const changed=s.onList?.(key)
      if(changed?.code)return changed
      return ctOk({workspace_id:body.workspace_id,folder_id:body.folder_id,results:found,totalNum:found.length})
    }
    if(path.endsWith('/manage/move')){
      s.moves.push(body)
      if(s.onMove)return s.onMove()
      rows[target+':'+dest]=files
      rows['45:d4']=[]
      return ctOk({job_id:'42',background:true,...body})
    }
    if(path.endsWith('/bulk/status')){
      assert.deepEqual(body,{job_id:'42'})
      return s.status??ctOk({job_id:'42',operation_status:'completed',errors:[]})
    }
    if(path.endsWith('/manage/create-folder')){
      s.created=body
      return ctOk({folder_id:'d8',workspace_id:body.workspace_id})
    }
    assert.fail(path)
  })
  s.rows=rows;s.spaces=spaces;s.moves=[]
  await s.drive.connect(false,'45')
  const [origin]=await s.drive.list('0')
  s.items=await s.drive.list(origin.id)
  const choices=await s.drive.moveFolders([],()=>true)
  assert.deepEqual(choices.map(row=>row.spaceId),['45','46'])
  const space=choices.find(row=>row.spaceId===target)
  const directory=(await s.drive.moveFolders([space],()=>true)).find(row=>row.id===dest)
  s.edit={current:()=>true,source:[origin],destination:[space,directory],submitted:0,confirmed:0}
  s.run=()=>s.drive.move(s.items,dest,s.edit)
  return s
}

test('CTFile moves one immutable batch to the chosen workspace, checks its job and both directories, and retains the source',async()=>{
  for(const same of [false,true]){
    const s=await ctMoving(same)
    await s.run()
    assert.deepEqual(s.moves,[{workspace_id:'45',ids:'f7,d5',target_folder_id:same?'d6':'d4',target_workspace_id:same?'45':'46'}])
    assert.equal(s.drive.readSpace(),'45')
    assert.deepEqual([s.edit.submitted,s.edit.confirmed],[2,2])
    await assert.rejects(s.run())
    assert.equal(s.moves.length,1)
  }
})

test('CTFile root targets are explicit and a dispatched synchronous move checks both sides even when stopped',async()=>{
  const s=await ctMoving()
  s.edit.destination.pop()
  s.onMove=()=>{
    s.edit.cancelled=true
    s.rows['46:d0'].push(...s.rows['45:d4'])
    s.rows['45:d4']=[]
    return ctOk({job_id:'',background:'0',success:true})
  }
  const submit=s.drive.move(s.items,'0',s.edit)
  await assert.rejects(s.drive.move(s.items,'0',{...s.edit,consumed:false}))
  await submit
  assert.equal(s.edit.confirmed,2)
  assert.deepEqual(s.moves,[{workspace_id:'45',ids:'f7,d5',target_folder_id:'d0',target_workspace_id:'46'}])
})

test('CTFile rejects stale selections, mismatched or denied paths, collisions and revoked access before moving',async()=>{
  for(const corrupt of [
    s=>s.edit.destination.shift(),s=>s.edit.destination.pop(),s=>s.edit.source.splice(0),
    s=>s.edit.destination[1].spaceId='45',s=>s.edit.destination[0].id='@ctfile:45',
    s=>s.rows['45:d0']=[{fid:'d4',name:'other'}],s=>s.rows['46:d0']=[{fid:'d4',name:'changed'}],
    s=>s.rows['45:d4']=[{...object,size:6},s.rows['45:d4'][1]],
    s=>s.rows['45:d4']=[{...object,can_move:0},s.rows['45:d4'][1]],
    s=>s.rows['46:d0']=[{fid:'d4',name:'Target',read_only:1}],
    s=>s.rows['46:d4']=[{fid:'d3',name:'ONE.bin'}],
    s=>s.spaces[1].owner_id='999',s=>s.spaces[1].read_only=1,s=>s.spaces[0].can_write=false,s=>s.spaces[1].can_move=false,
    s=>s.onList=key=>key==='46:d4'&&ctOk({results:[],totalNum:0,has_more:true}),
    s=>s.onList=key=>key==='46:d4'&&ctOk({results:[],workspace_id:'45'}),
    s=>s.onList=()=>s.version++,s=>s.onList=()=>s.edit.cancelled=true,
    s=>s.onList=key=>{if(key==='46:d4')s.spaces[1].can_write=false}
  ]){
    const s=await ctMoving()
    corrupt(s)
    await assert.rejects(s.run(),String(corrupt))
    assert.equal(s.moves.length,0,String(corrupt))
    assert.equal(s.edit.submitted,0)
  }
  const s=await ctMoving(true)
  s.edit.destination=[s.edit.destination[0],...s.edit.source,s.items[1]]
  await assert.rejects(s.drive.move(s.items,'d5',s.edit))
  assert.equal(s.moves.length,0)
})

test('CTFile uncertain jobs, wrong target echoes and incomplete postconditions never confirm or replay',async()=>{
  for(const corrupt of [
    s=>s.onMove=()=>{throw Error('response lost')},
    s=>s.onMove=()=>ctOk({success:true}),
    s=>s.onMove=()=>ctOk({background:true}),
    s=>s.onMove=()=>{s.version++;return ctOk({job_id:'42'})},
    s=>s.status=ctOk({status:'completed',job_id:'43'}),
    s=>s.status=ctOk({status:'completed',target_workspace_id:'45'}),
    s=>s.status=ctOk({status:'completed',target_folder_id:'d8'}),
    s=>s.status=ctOk({status:'completed',errors:[1]}),
    s=>s.status={code:200,success:false,data:{success:true,status:'completed'}},
    s=>s.onMove=()=>{s.rows['46:d4']=s.rows['45:d4'];return ctOk({success:true})},
    s=>s.onMove=()=>{s.rows['46:d4']=[{...object,fid:'f8'},s.rows['45:d4'][1]];s.rows['45:d4']=[];return ctOk({success:true})}
  ]){
    const s=await ctMoving()
    corrupt(s)
    await assert.rejects(s.run(),String(corrupt))
    await assert.rejects(s.run())
    assert.deepEqual([s.moves.length,s.edit.submitted,s.edit.confirmed],[1,2,0],String(corrupt))
  }
})

test('CTFile creates a folder only under the rechecked target, without switching the source workspace',async()=>{
  const s=await ctMoving()
  await s.drive.createMoveFolder(s.edit.destination,'new',()=>true)
  assert.deepEqual(s.created,{workspace_id:'46',folder_id:'d4',name:'new'})
  assert.equal(s.drive.uploadSpace(),'45')
  s.spaces[1].owner_id='999'
  await assert.rejects(s.drive.createMoveFolder(s.edit.destination,'other',()=>true))
  assert.equal(s.created.name,'new')
})

test('CTFile shares exactly one current file or folder with account defaults in its own workspace',async()=>{
  for(const [initial,receipt,expected] of [
    [object,{share_links:[linkReply]},ctLink],
    [object,{share_links:[{...linkReply,url:ctLink+'?p=0123',passcode:'0123'}]},ctLink+' 提取码：0123'],
    [{fid:'d8',name:'folder'},{share_links:[{id:'d8',url:'https://url.ctfile.cn/dir/123-8-a1'}],passcode:'A9'},
      'https://url.ctfile.cn/dir/123-8-a1 提取码：A9']]){
    const s=await ctShare({initial,reply:ctOk(receipt)})
    assert.equal(await s.run(),expected)
    assert.deepEqual(s.writes().map(req=>req.body),[{ids:initial.fid,workspace_id:'45'}])
    assert.deepEqual(s.calls.map(req=>req.url.pathname),['/v4/user/auth/exchange-token','/v4/workspace/manage/list',
      '/v4/file/browse/list','/v4/workspace/manage/list','/v4/file/browse/list',createRoute])
    assert.deepEqual(s.calls[4].body,s.calls[2].body)
    assert.ok(s.calls.slice(1).every(req=>req.url.origin==='https://api.ctfile.com'&&
      req.headers.Authorization==='Bearer synthetic-bearer'&&!req.headers.Cookie))
  }
})

test('CTFile rejects nondefault options, foreign space, changed ownership and replaced parent entries before sharing',async()=>{
  const invalid=await ctShare()
  for(const [code,change] of [['abcd',false],['',true],['xxxx',true]])await assert.rejects(invalid.run(code,change))
  assert.equal(invalid.calls.length,3)
  for(const denied of [{owner_id:'456'},{can_write:false},{read_only:1}]){
    for(const opts of [{space:{...owned,...denied}},{spaces:ctOk({workspaces:[{...owned,...denied}]})}]){
      const s=await ctShare(opts)
      await assert.rejects(s.run())
      assert.equal(s.writes().length,0)
      assert.equal(s.drive.uploadSpace(),'')
      await assert.rejects(s.drive.createFolder('0','new'))
      assert.ok(!s.calls.some(req=>req.url.pathname.endsWith('/create-folder')))
    }
  }
  for(const listing of [ctPage(),ctPage(object,object),ctPage({...object,fid:'f8'}),ctPage({...object,name:'changed'}),
    ctPage({...object,mtime:'1770000001'}),ctPage({...object,size:9}),ctPage({...object,workspace_id:'46'}),
    ctOk({folder_id:'d5',results:[object],totalNum:1}),ctPage({...object,key:'f88'})]){
    const s=await ctShare({listing})
    await assert.rejects(s.run())
    assert.equal(s.writes().length,0)
  }
  const expired=await ctShare({listing:{code:401}})
  await assert.rejects(expired.run(),/登录已过期/)
  assert.equal(expired.writes().length,0)
  const changed=await ctShare({listing:()=>{changed.version+=2;return ctPage(object)}})
  await assert.rejects(changed.run(),/登录状态/)
  assert.equal(changed.writes().length,0)
})

test('CTFile scans paginated workspace access without double dispatch on concurrent confirms',async()=>{
  const first=ctOk({workspaces:[{...owned,id:'1'}],has_more:true,next_start:1})
  const second=ctOk({workspaces:[owned],has_more:false})
  const s=await ctShare({spaces:[first,second]})
  const started=s.run()
  await assert.rejects(s.run(),/重复/)
  assert.equal(await started,ctLink)
  assert.deepEqual(s.calls[4].body,{start:1,pagesize:100})
  assert.equal(s.writes().length,1)
  for(const spaces of [[first,ctOk({workspaces:[owned,owned]})],
    [ctOk({workspaces:[owned],has_more:true,next_start:0}),second],ctOk({workspaces:[{...owned,can_write:[1]}]})]){
    const x=await ctShare({spaces})
    await assert.rejects(x.run())
    assert.equal(x.writes().length,0)
  }
})

test('CTFile checks the single receipt, route, code and credentials and never repeats a possibly accepted write',async()=>{
  const urls=['https://url.ctfile.com.evil.test/f/123-7','https://url.ctfile.com:9443/f/123-7',
    'https://me@url.ctfile.com/f/123-7','https://url.ctfile.com/help/f/123-7',
    'https://url.ctfile.com/d/123-7','https://url.ctfile.com/f/123-9-aa',
    ctLink+'?token=hidden',ctLink+'?p=x&p=y',ctLink+'#https://other.test',ctLink+'%0a','http://url.ctfile.com/f/123-7']
  for(const reply of [{http:401},{http:307},()=>{throw Error('synthetic-bearer')},ctOk({share_links:[]}),
    ctOk({share_links:[linkReply,linkReply]}),ctOk({share_links:[linkReply],success:false}),
    ctOk({share_links:[{...linkReply,passcode:'aaa'}],passcode:'bbb'}),
    {...ctOk({share_links:[linkReply],success:true}),success:false},
    {...ctOk({share_links:[linkReply]}),share_links:[linkReply]},ctOk({share_links:[linkReply],ids:'f9'}),
    ctOk({share_links:[linkReply],status:'failed'}),ctOk({share_links:[linkReply],workspace_id:'1'}),
    ...[{id:'f8'},{success:false},{workspace_id:'99'},{passcode:'secret\n123'},{passcode:['bad']},
      ...urls.map(url=>({url}))].map(patch=>ctOk({share_links:[{...linkReply,...patch}]}))]){
    const s=await ctShare({reply})
    await assert.rejects(s.run(),/^Error: 城通分享结果未确认，请到官网核对，勿重复提交$/)
    assert.equal(s.writes().length,1)
  }
})

const dashboard="<script>var vei='sample';var api='/doupload.php?uid=123';</script>"
const lanFile={f_id:'iExample123',is_newd:'author.lanzouu.com',pwd:'A1'}
const lanDir={new_url:'https://wwanc.lanzouq.com/b02vrzkcrg',pwd:'aa'}
const lanPages=()=>[{zt:1,text:[{fol_id:'123',name:'folder'}]},
  {zt:1,text:[{id:'123',name_all:'one.zip',size:'1.5 M'}]},{zt:2}]

// Exercise only the listing metadata and operation receipts already used by
// these tests. No filesystem, real account, file body or HTTP transport.
async function lanEdit(){
  const pages=lanPages()
  pages[1].text.push({...pages[1].text[0],id:'124',name_all:'two.zip'})
  const root=pages[0].text[0]
  const empty=()=>[{zt:1,text:[]},{zt:2}]
  const lists=new Map([['-1',pages],[root.fol_id,empty()]])
  const writes=[]
  const s=open('lanzou',request=>{
    if(request.method==='GET')return s.identity??dashboard
    const {task,folder_id,pg}=request.body
    if(task==='47'||task==='5')return lists.get(folder_id)?.[task==='47'?0:Number(pg)]
    writes.push(request.body)
    return s.reply?.(request.body)??{zt:1}
  })
  const [folder,one,two]=await s.drive.list('0')
  const edit=(destination=[])=>({source:[],destination,submitted:0,confirmed:0,current:()=>true})
  return Object.assign(s,{folder,one,two,pages,root,lists,empty,writes,edit})
}

test('Lanzou moves multiple files in order after checking both paths and the current login',async()=>{
  const s=await lanEdit()
  const edit=s.edit([s.folder])
  await s.drive.move([s.two,s.one],s.folder.id,edit)
  assert.deepEqual(s.writes,['124','123'].map(file_id=>({task:'20',file_id,folder_id:'123'})))
  assert.deepEqual([edit.submitted,edit.confirmed],[2,2])
  await assert.rejects(s.drive.move([s.two,s.one],s.folder.id,edit))
  assert.equal(s.writes.length,2)
})

test('Lanzou rejects stale sources, colliding targets, changed logins and invalid moves before any write',async()=>{
  for(const reason of ['login','name','duplicate','conflict','folder','destination','root','missing','account']){
    const s=await lanEdit()
    const edit=s.edit([s.folder])
    const items=[s.one,s.two]
    if(reason==='login')s.identity=dashboard.replace('123','567')
    if(reason==='name')s.pages[1].text[1].name_all='changed'
    if(reason==='duplicate')items.push(s.one)
    if(reason==='conflict')s.lists.set('123',[s.empty()[0],{zt:1,text:[{id:'99',name_all:s.two.name.toUpperCase()}]},{zt:2}])
    if(reason==='folder')items.push(s.folder)
    if(reason==='destination')edit.destination=[]
    if(reason==='root')items.push({...s.one,id:'f:0'})
    if(reason==='missing')s.pages[1].text.pop()
    if(reason==='account')edit.current=()=>false
    await assert.rejects(s.drive.move(items,s.folder.id,edit))
    assert.equal(s.writes.length,0,reason)
  }
})

test('Lanzou deletes a whole selection in postorder, keeping same-number files and folders distinct',async()=>{
  const s=await lanEdit()
  const child={...s.root,fol_id:'124',name:'inner'}
  const leaf={...s.pages[1].text[1],id:'125'}
  s.lists.set('123',[{zt:1,text:[child]},{zt:2}])
  s.lists.set('124',[s.empty()[0],{zt:1,text:[leaf]},{zt:2}])
  s.reply=({folder_id,file_id})=>{
    if(file_id==='125')s.lists.set('124',s.empty())
    if(folder_id==='124')s.lists.set('123',s.empty())
  }
  const edit=s.edit()
  await s.drive.remove([s.folder,s.one],edit)
  assert.deepEqual(s.writes,[{task:'6',file_id:'125'},{task:'3',folder_id:'124'},
    {task:'3',folder_id:'123'},{task:'6',file_id:'123'}])
  assert.deepEqual([edit.submitted,edit.confirmed],[4,4])
})

test('Lanzou scans every subtree before deleting and rejects root, cycles, overlap and incomplete pages',async()=>{
  for(const problem of ['root','cycle','overlap','failedPage','failedEnd','lateChild']){
    const s=await lanEdit()
    const selected=[s.one,s.folder]
    if(problem==='root')selected.push({...s.folder,id:'0'})
    if(problem==='cycle')s.lists.set('123',[s.pages[0],{zt:2}])
    if(problem==='overlap')s.lists.set('123',[s.empty()[0],s.pages[1],{zt:2}])
    if(problem==='failedPage')s.lists.set('123',[s.empty()[0],{zt:4}])
    if(problem==='failedEnd')s.lists.set('123',[s.empty()[0],{zt:2,success:false}])
    if(problem==='lateChild')s.reply=()=>{s.lists.set('123',[s.empty()[0],s.pages[1],{zt:2}])}
    await assert.rejects(s.drive.remove(selected,s.edit()))
    assert.equal(s.writes.length,problem==='lateChild'?1:0,problem)
    assert.ok(!s.writes.some(body=>body.task==='3'))
  }
})

test('Lanzou stop retires outstanding receipts but submits no later writes',async()=>{
  for(const early of [true,false]){
    const s=await lanEdit()
    const edit=s.edit()
    const seen=[]
    edit.progress=(confirmed,total)=>{
      seen.push([confirmed,total])
      if(early)edit.cancelled=true
    }
    s.reply=()=>{edit.cancelled=true;return{zt:1}}
    await assert.rejects(s.drive.remove([s.one,s.two],edit),/停止/)
    assert.deepEqual(seen,early?[[0,2]]:[[0,2],[1,2]])
    assert.deepEqual([edit.submitted,edit.confirmed,s.writes.length],early?[0,0,0]:[1,1,1])
  }
})

test('Lanzou stops at the first unknown result and cannot replay a confirmation or follow an account switch',async()=>{
  for(const reason of ['lost','login','invalid','switch','cookie']){
    const s=await lanEdit()
    const edit=s.edit()
    s.reply=()=>{
      if(s.writes.length===1)return {zt:1}
      if(reason==='lost')throw new Error('unexpected body')
      if(reason==='login')return {zt:9}
      if(reason==='invalid')return {zt:1,success:false}
      if(reason==='switch')s.version+=2
      if(reason==='cookie')s.cookie=''
      return {zt:1}
    }
    const selected=[s.one,s.two,s.folder]
    await assert.rejects(s.drive.remove(selected,edit))
    assert.deepEqual([edit.submitted,edit.confirmed],[2,1],reason)
    await assert.rejects(s.drive.remove(selected,edit))
    assert.equal(s.writes.length,2)
  }
})
async function lanShare(replies,pages=lanPages()){
  const s=open('lanzou',[...lanPages(),...pages,...replies])
  const [folder,file]=await s.drive.list('0')
  s.run=(dir=false,pass='',change=false)=>s.drive.shareLink('0',dir?folder:file,pass,change)
  s.tasks=()=>s.calls.slice(6).filter(req=>req.method==='POST').map(req=>req.body)
  return s
}

test('Lanzou existing links use read-only file 22 or folder 18 and never disclose account credentials',async()=>{
  for(const [dir,info,expected] of [[false,lanFile,'https://author.lanzouu.com/iExample123 提取码：A1'],
    [true,lanDir,lanDir.new_url+' 提取码：aa'],[false,{f_id:'iExample123'},'https://pan.lanzoui.com/iExample123']]){
    const s=await lanShare([{zt:1,info}])
    assert.equal(await s.run(dir),expected)
    assert.deepEqual(s.tasks(),[dir?{task:'18',folder_id:'123'}:{task:'22',file_id:'123'}])
    assert.ok(s.calls.every(req=>req.url.origin==='https://pc.woozooo.com'&&req.headers.Cookie===s.cookie))
  }
  for(const patch of [{is_newd:'evil.test'},{is_newd:'https://url.lanzouu.com/private'},
    {f_id:'https://bad.lanzouq.com.evil.test/iExample123'},{f_id:'//evil.test/iExample123'},
    {f_id:'https://www.lanzouq.com/login'},{f_id:'a/b'},{f_id:'iExample123?session=hidden'},
    {file_id:'9'},{pwd:'unsafe password'}]){
    const s=await lanShare([{zt:1,info:{...lanFile,...patch}}])
    await assert.rejects(s.run())
    assert.deepEqual(s.tasks(),[{task:'22',file_id:'123'}])
  }
})

test('Lanzou password change explicitly enables a nonempty code once and reads the same item back',async()=>{
  for(const [dir,pass,info] of [[false,'Ab39Zd012345',lanFile],[true,'a7B9',lanDir],[true,'01',lanDir],[false,'https',lanFile]]){
    const s=await lanShare([dashboard,{zt:1},{zt:1,info:{...info,pwd:pass}}])
    assert.equal(await s.run(dir,pass,true),(dir?lanDir.new_url:'https://author.lanzouu.com/iExample123')+' 提取码：'+pass)
    const ref=dir?{folder_id:'123'}:{file_id:'123'}
    assert.deepEqual(s.tasks(),[{task:dir?'16':'23',...ref,shows:'1',shownames:pass},{task:dir?'18':'22',...ref}])
  }
  const invalid=await lanShare([])
  for(const code of ['','a','abc1234567890','a b','a&b',' Ab12','ab\n'])await assert.rejects(invalid.run(false,code,true))
  await assert.rejects(invalid.run(false,'Ab12',false))
  assert.equal(invalid.calls.length,3)
  for(const html of [dashboard.replace('123','567'),'<html>verify</html>',{http:401}]){
    const s=await lanShare([html])
    await assert.rejects(s.run(false,'Ab12',true))
    assert.deepEqual(s.tasks(),[])
  }
  const stale=await lanShare([],[{zt:1,text:[]},{zt:2}])
  await assert.rejects(stale.run())
  assert.equal(stale.calls.length,5)
})

test('a Lanzou write cannot be replayed or reported successful after lost, inconsistent or stale confirmation',async()=>{
  const verified={zt:1,info:{...lanFile,pwd:'Ab12'}}
  for(const replies of [[{http:503}],[{zt:9}],[()=>{throw new Error('secret')}],[{zt:true},verified],
    [{zt:1,success:false},verified],[{zt:1,info:{file_id:'999'}},verified],[{zt:1},{zt:1,info:lanFile}],
    [{zt:1},{zt:1,info:{...lanFile,pwd:'ab12'}}],[{zt:1},{zt:1,info:{...lanFile,pwd:'Ab12',file_id:6}}]]){
    const s=await lanShare([dashboard,...replies])
    await assert.rejects(s.run(false,'Ab12',true),/^Error: 蓝奏提取码设置结果未确认，请到官网核对，勿重复提交$/)
    assert.equal(s.tasks().filter(body=>body.task==='23').length,1)
  }
  const switcher=await lanShare([dashboard,()=>{switcher.version+=2;return {zt:1}},verified])
  await assert.rejects(switcher.run(false,'Ab12',true),/官网核对/)
  assert.deepEqual(switcher.tasks().map(b=>b.task),['23'])
})
