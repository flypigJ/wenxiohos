import {test} from 'node:test'
import {createHash} from 'node:crypto'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const source = ['Files.ts','ContentLinks.ts','ShareCapabilities.ts','BaiduContent.ets','CookieDrive.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const build = new Function('accountCookie','rcp','hash','util','AccountStore','Pan115Content','cryptoFramework',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn {CookieDrive,BaiduContent}')
function fixture(platform,replies,pinned){
  const state={cookie:platform==='baidu'?'BDUSS=mock':'mock',calls:[],checks:[],version:0}
  const {CookieDrive,BaiduContent}=build(async (url,source)=>{state.checks.push({url,source});return source ?? state.cookie},{
    Request:class{constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body:new URLSearchParams(body)})}},
    createSession(opts){
      assert.equal(opts.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        state.calls.push(req)
        const next=replies.shift()
        const answer=typeof next==='function'?next(state):next
        assert.ok(answer,'unexpected exchange')
        return {statusCode:answer.http ?? 200, headers:answer.headers ?? {}, toString:()=>typeof answer==='string'?answer:JSON.stringify(answer)}
      }}
    }
  }, {createHash:name=>{const h=createHash(name);return{update:a=>h.update(Buffer.from(a)),digest:()=>h.digest('hex')}}},
    {generateRandomUUID:()=> 'e99a367c-f3ff-4e82-8f80-7def97c3d020', TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}}},
    {watching(id){ assert.equal(id,platform); const v=state.version; return ()=>v===state.version }},
    class { async direct(item,cookie){return state.issue(item,cookie)} },
    {createRandom:()=>({generateRandomSync:n=>({data:new Uint8Array(n).fill(state.draws=(state.draws??0)+1)})})})
  state.drive=new CookieDrive(platform,pinned)
  state.content=BaiduContent
  return state
}
test('Baidu and 115 read the authenticated user from the fixed profile route, not the request cookie',async()=>{
  const baidu=fixture('baidu',['{"errno":0,"uk":9223372036854775807}',{errno:0,username:'identical'},{errno:-6}],
    'BDUSS=synthetic')
  assert.equal(await baidu.drive.identify(),'9223372036854775807')
  assert.equal(baidu.calls[0].url.origin,'https://pan.baidu.com')
  assert.equal(baidu.calls[0].url.pathname,'/rest/2.0/xpan/nas')
  assert.equal(baidu.calls[0].url.searchParams.get('method'),'uinfo')
  assert.equal(await baidu.drive.identify(),'')
  await assert.rejects(baidu.drive.identify(),/登录已过期/)
  const pan=fixture('pan115',[{state:true,data:{user_id:54}},{state:true,data:{nick_name:'other'}},
    {state:false,data:{user_id:78}}],'UID=100; CID=synthetic; SEID=test')
  assert.equal(await pan.drive.identify(),'54')
  assert.equal(pan.calls[0].url.href,'https://my.115.com/?ct=ajax&ac=nav')
  assert.equal(await pan.drive.identify(),'')
  await assert.rejects(pan.drive.identify())
  for(const req of [...pan.calls,...baidu.calls]){
    assert.equal(req.method,'GET')
    assert.doesNotMatch(req.url.href,/synthetic|UID=|BDUSS=/)
  }
})

const baiduFile={path:'/a.txt',server_filename:'a.txt',fs_id:'111',size:4,isdir:0,server_mtime:1770000000}
const baiduItem=row=>({id:row.path,name:row.server_filename,grant:row.fs_id,folder:row.isdir===1,bytes:row.size??0})
const shareOk={errno:0,shorturl:'https://pan.baidu.com/s/1fixture'}
test('Baidu never shares or mutates a replacement at a cached path',async()=>{
  for(const action of ['share','delete','move','rename']){
    const s=fixture('baidu',[{errno:0,list:[baiduFile]},state=>
      state.calls.at(-1).method==='POST'?shareOk:{errno:0,info:[{...baiduFile,fs_id:'222'}]}
    ],'BDUSS=synthetic')
    const rows=await s.drive.list('0')
    assert.equal(rows[0].grant,'111')
    const request=action==='share'?s.drive.share(rows,'x3Y7',7):action==='delete'?s.drive.remove(rows):
      action==='move'?s.drive.move(rows,'/target'):s.drive.writeName('0','new.txt',rows[0])
    await assert.rejects(request,/刷新/,action)
    assert.deepEqual(s.calls.map(req=>req.method),['GET','GET'])
  }
})

test('115 cannot claim a protected link after an inner failure in the second receipt',async()=>{
  for(const data of [{success:false},{state:false},{errno:401},{errNo:99},{error_code:'123'},
    {code:403},{success:0},{state:0}]){
    const s=fixture('pan115',[{state:true,data:{share_code:'abc'}},{state:true,data}])
    await assert.rejects(s.drive.share([{id:'4'}],'Ab12',1),/已创建/,JSON.stringify(data))
    assert.equal(s.calls.length,2)
    const first=fixture('pan115',[{state:true,data:{share_code:'abc',...data}},{state:true}])
    await assert.rejects(first.drive.share([{id:'4'}],'Ab12',1))
    assert.equal(first.calls.length,1)
  }
})

test('Baidu requires stable identity and complete live metadata, not inferred or partial matches',async()=>{
  for(const fs_id of [undefined,null,'','0','-1','1.1','abc']){
    const s=fixture('baidu',[{errno:0,list:[{...baiduFile,fs_id}]}],'BDUSS=synthetic')
    const rows=await s.drive.list('0')
    await assert.rejects(s.drive.share(rows,'x3Y7',7),/刷新/)
    assert.equal(s.calls.length,1)
  }
  for(const changes of [{path:'/other'},{path:undefined},{fs_id:'222'},{fs_id:undefined},
    {size:3},{size:undefined},{isdir:1},{isdir:undefined},{errno:12},{server_filename:'other'},
    {server_mtime:1770000001}]){
    const s=fixture('baidu',[{errno:0,list:[baiduFile]},{errno:0,info:[{...baiduFile,...changes}]}],'BDUSS=synthetic')
    await assert.rejects(s.drive.share(await s.drive.list('0'),'x3Y7',7),/刷新/)
    assert.deepEqual(s.calls.map(r=>r.method),['GET','GET'])
  }
  for(const changes of [{size:undefined},{size:-1},{isdir:undefined},{isdir:9}]){
    const s=fixture('baidu',[{errno:0,list:[{...baiduFile,...changes}]}],'BDUSS=synthetic')
    await assert.rejects(s.drive.share(await s.drive.list('0'),'x3Y7',7),/刷新/)
    assert.equal(s.calls.length,1)
  }
  const other={...baiduFile,path:'/b.txt',server_filename:'b.txt',fs_id:'222'}
  for(const info of [[],[baiduFile],[baiduFile,baiduFile],[baiduFile,other,{...baiduFile,fs_id:333}]]){
    const s=fixture('baidu',[{errno:0,info}],'BDUSS=synthetic')
    await assert.rejects(s.drive.share([baiduItem(baiduFile),baiduItem(other)],'x3Y7',7),/刷新/)
    assert.deepEqual(s.calls.map(r=>r.method),['GET'])
  }
})

test('Baidu validates every metadata batch before one immutable write, including late replacements',async()=>{
  const files=Array.from({length:12},(_,i)=>{
    const name='样'.repeat(96)+i+'.txt'
    return {...baiduFile,path:'/'+name,server_filename:name,fs_id:String(i+1)}
  })
  for(const replaced of [true,false]){
    const selection=files.map(baiduItem)
    const exchange=state=>{
      const req=state.calls.at(-1)
      if(req.method==='POST')return shareOk
      assert.ok(req.url.href.length<8192)
      const paths=JSON.parse(req.url.searchParams.get('target'))
      // Simulate the visible list changing while the background request resolves.
      selection.at(-1).id='/replacement.txt'
      const info=files.filter(f=>paths.includes(f.path)).map(f=>replaced&&f===files.at(-1)?{...f,fs_id:'999'}:f)
      return {errno:0,info}
    }
    const s=fixture('baidu',Array(files.length+1).fill(exchange),'BDUSS=synthetic')
    const operation=s.drive.share(selection,'x3Y7',7)
    if(replaced) await assert.rejects(operation,/刷新/)
    else assert.equal(await operation,shareOk.shorturl+' 提取码：x3Y7')
    const reads=s.calls.filter(req=>req.method==='GET')
    const writes=s.calls.filter(req=>req.method==='POST')
    const expected=files.map(f=>f.path)
    assert.ok(reads.length>1)
    assert.deepEqual(reads.flatMap(req=>JSON.parse(req.url.searchParams.get('target'))),expected)
    assert.equal(writes.length,replaced?0:1)
    if(!replaced)assert.deepEqual(JSON.parse(writes[0].body.get('path_list')),expected)
  }
})

test('Baidu generates a fresh code for every automatic share and remains protected for long-lived links', async()=>{
  const metadata={errno:0,info:[baiduFile]}
  const s=fixture('baidu',[metadata,shareOk,metadata,shareOk],'BDUSS=synthetic')
  const files=[baiduItem(baiduFile)]
  await assert.rejects(s.drive.share(files,'',0))
  await assert.rejects(s.drive.share(files,'',0,{access:'public'}))
  assert.equal(s.calls.length,0)
  for(const i of [1,3]) {
    const result=await s.drive.share(files,'',0,{access:'random'})
    const body=s.calls[i].body
    assert.equal(body.get('schannel'),'4')
    assert.equal(body.get('period'),'0')
    assert.match(body.get('pwd'),/^[a-z0-9]{4}$/)
    assert.equal(result,shareOk.shorturl+' 提取码：'+body.get('pwd'))
  }
  assert.notEqual(s.calls[1].body.get('pwd'),s.calls[3].body.get('pwd'))
})

test('115 uses the original server code, omits receive_code updates and verifies the actual duration',async()=>{
  for(const reply of [{},{receive_code:'aB23'},{receive_code:'bad1'},{share_duration:30}]) {
    const s=fixture('pan115',[{state:true,data:{share_code:'id',receive_code:'aB23'}},
      {state:true,data:{share_duration:-1,...reply}}])
    const operation=s.drive.share([{id:'12'}],'',0,{access:'server'})
    if(reply.receive_code==='bad1'||reply.share_duration===30) await assert.rejects(operation,/已创建/)
    else assert.equal(await operation,'https://115cdn.com/s/id 提取码：aB23')
    assert.equal(s.calls[1].body.get('share_duration'),'-1')
    assert.equal(s.calls[1].body.has('receive_code'),false)
    assert.equal(s.calls.length,2)
  }
})

test('Baidu posts one protected share for exact paths and refuses unstable or mismatched receipts',async()=>{
  const file={path:'/课程/A & B.mp4',server_filename:'A & B.mp4',size:5,fs_id:'90071992547409937',isdir:0}
  const folder={path:'/课程/材料',server_filename:'材料',fs_id:'42',isdir:1}
  const rows=[file,folder].map(baiduItem)
  const metadata={errno:0,info:[folder,file]}
  const reply={...shareOk,fs_id_list:[42,file.fs_id]}
  const s=fixture('baidu',[metadata,reply],'BDUSS=synthetic')
  assert.equal(await s.drive.share(rows,'x3Y7',30),reply.shorturl+' 提取码：x3Y7')
  assert.equal(s.calls.length,2)
  const [check,req]=s.calls
  assert.equal(check.method,'GET')
  assert.equal(check.url.origin+check.url.pathname,'https://pan.baidu.com/api/filemetas')
  assert.deepEqual(JSON.parse(check.url.searchParams.get('target')),rows.map(item=>item.id))
  assert.equal(check.url.searchParams.has('dlink'),false)
  assert.equal(check.headers.Cookie,req.headers.Cookie)
  assert.equal(req.method,'POST')
  assert.equal(req.url.origin+req.url.pathname,'https://pan.baidu.com/share/pset')
  assert.doesNotMatch(req.url.href,/x3Y7|synthetic/)
  assert.deepEqual(Object.fromEntries(req.body),{path_list:JSON.stringify(rows.map(row=>row.id)),schannel:'4',
    channel_list:'[]',period:'30',pwd:'x3Y7'})
  const exact=fixture('baidu',[metadata,'{"errno":0,"shorturl":"https://pan.baidu.com/s/1fixture","fs_id_list":[90071992547409937,42]}'],'BDUSS=synthetic')
  assert.equal(await exact.drive.share(rows,'x3Y7',30),reply.shorturl+' 提取码：x3Y7')
  for(const patch of [{shorturl:'https://pan.baidu.com.evil/s/1fake'},{errno:115},{pwd:'wrong'},{period:0},
    {fs_id_list:[42,'90071992547409938']},{fs_id_list:[42,42]},{fs_id_list:[42]},
    {fsid_list:[42,43]},{fid_list:[42,43]},{fsids:[42,43]},{data:{fs_id_list:[42,43]}},{fs_id:42},
    {path_list:['/other']},{schannel:0},{errno:-6},{http:503},{shorturl:'https://pan.baidu.com/s/1a?token=secret'}]){
    const fail=fixture('baidu',[metadata,{...reply,...patch}],'BDUSS=synthetic')
    await assert.rejects(fail.drive.share(rows,'x3Y7',30))
    assert.deepEqual(fail.calls.map(r=>r.method),['GET','POST'])
  }
  for(const bad of ['', '/', '/a/../b','/a//b','/folder/', 'relative','/a\\b']){
    const reject=fixture('baidu',[],'BDUSS=synthetic')
    await assert.rejects(reject.drive.share([{id:bad}],'x3Y7',1))
    assert.equal(reject.calls.length,0)
  }
})

test('a late response after a browser account switch cannot be copied or drive a 115 update',async()=>{
  for(const platform of ['pan115','baidu']){
    const responses=platform==='baidu'?[{errno:0,info:[baiduFile]}]:[]
    responses.push(state=>{
      state.cookie='BDUSS=other'
      return platform==='baidu'?{errno:0,shorturl:'https://pan.baidu.com/s/1s'}:{state:true,data:{share_code:'id'}}
    })
    const s=fixture(platform,responses)
    s.cookie='BDUSS=fixture'
    await assert.rejects(s.drive.share([platform==='baidu'?baiduItem(baiduFile):{id:'4'}],'Bd12',1))
    assert.equal(s.calls.filter(r=>r.method==='POST').length,1)
  }
  const changed=fixture('baidu',[state=>{state.cookie='BDUSS=other';return {errno:0,info:[baiduFile]}}])
  changed.cookie='BDUSS=fixture'
  await assert.rejects(changed.drive.share([baiduItem(baiduFile)],'Bd12',1),/登录/)
  assert.deepEqual(changed.calls.map(r=>r.method),['GET'])
})

test('Baidu uses exact parent and refuses a changed identity before mutation',async()=>{
  const file={path:'/a/test',server_filename:'test',isdir:0,size:5,fs_id:'123'}
  const s=fixture('baidu',[{errno:0,list:[file]},{errno:0,list:[file]},{errno:0}])
  s.cookie='BDUSS=fixture'
  const [row]=await s.drive.list('/a')
  await s.drive.move([row],'0')
  assert.deepEqual(JSON.parse(s.calls[2].body.get('filelist')),[{path:'/a/test',dest:'/',newname:'test'}])
  s.cookie='other'
  await assert.rejects(s.drive.remove([row]),/登录/)
  assert.equal(s.calls.length,3)
  await assert.rejects(fixture('baidu',[{errno:0,list:[{path:'/outside',server_filename:'outside'}]}]).drive.list('/a'))
})
test('115 paginates using returned count, writes form fields to the pinned host',async()=>{
  const s=fixture('pan115',[{state:true,count:2,data:[{cid:'9',n:'docs'}]},
    {state:true,count:2,data:[{fid:'89',n:'old'}]},{state:true}])
  const rows=await s.drive.list('0')
  assert.equal(rows[0].folder,true)
  assert.equal(s.calls[1].url.searchParams.get('offset'),'1')
  await s.drive.writeName('0','new',rows[1])
  assert.equal(s.calls[2].body.get('files_new_name[89]'),'new')
  assert.ok(s.calls.every(c=>c.url.host==='webapi.115.com'))
  assert.ok(s.calls.every(c=>/^Mozilla\/5\.0 .*Chrome\/131\./.test(c.headers['User-Agent'])))
})

test('115 scopes download permission to each file, preserves missing versus zero bytes, and validates save targets',async()=>{
  const file={fid:'9',n:'file',pc:'pick'}
  const s=fixture('pan115',[{state:true,data:[file,{...file,fid:'10',s:'0'},
    {...file,fid:'11',s:34,canDownload:false},{...file,fid:'12',s:'34e0'},
    {...file,fid:'13',s:34,file_size:35},{...file,fid:'14',s:34,pc:''}]}])
  const [missing,empty,...blocked]=await s.drive.list('0')
  assert.equal(missing.exactBytes,false)
  assert.equal(empty.bytes,0)
  assert.notEqual(empty.exactBytes,false)
  for(const row of blocked) {
    assert.equal(row.downloadBlocked,true)
    await assert.rejects(s.drive.direct(row),/选择/)
  }
  for(const target of ['', '@family', '-1','01']) await assert.rejects(s.drive.receive([empty],'share','',target),/115/)
  assert.equal(s.calls.length,1)
  for(const result of [{state:true,errno:5},{state:true,data:{success:false}},{state:true,data:{errno:1}}]){
    const x=fixture('pan115',[result])
    await assert.rejects(x.drive.receive([empty],'share','','0'),/拒绝|未确认/)
    assert.equal(x.calls.length,1)
  }
})

test('115 returns a scoped download source without replacing the ticket with login cookies',async()=>{
  const source={url:'https://cdn.115.com/file',headers:{Cookie:'acw_tc=temporary'}}
  const s=fixture('pan115',[],'UID=synthetic')
  const file={id:'91',name:'a.txt',folder:false,grant:'pick',bytes:12}
  s.issue=(row,cookie)=>{
    assert.equal(row.id,file.id)
    assert.equal(cookie,'UID=synthetic')
    return source
  }
  assert.deepEqual(await s.drive.direct(file),source)
  assert.deepEqual(s.drive.downloadHeaders(source.url),source.headers)
  assert.deepEqual(s.drive.downloadHeaders(source.url+'2'),{})
  s.version++
  assert.deepEqual(s.drive.downloadHeaders(source.url),{})
  s.issue=()=>{s.version++;return source}
  await assert.rejects(s.drive.direct(file),/登录状态/)
})

test('115 saves selected files together and confirms password and expiry before copying a link',async()=>{
  const rows=[{id:'4'},{id:'9'}]
  const state=fixture('pan115',[{state:true},{state:true,data:{share_code:'test'}},{state:true}])
  for (const id of ['00','04','-1']) await assert.rejects(state.drive.share([...rows,{id}],'K1c4',7),/115/)
  assert.equal(state.calls.length,0)
  await state.drive.receive(rows,'abc','Q2w3')
  assert.equal(state.calls[0].body.get('file_id'),'4,9')
  assert.equal(state.calls[0].body.get('cid'),'0')
  assert.equal(await state.drive.share(rows,'K1c4',7),'https://115cdn.com/s/test 提取码：K1c4')
  assert.equal(state.calls[2].body.get('receive_code'),'K1c4')
  assert.equal(state.calls[2].body.get('share_duration'),'7')
  const partial=fixture('pan115',[{state:true,data:{share_code:'abc'}},{state:false}])
  await assert.rejects(partial.drive.share(rows,'Ab12',1),/已创建/)
  assert.equal(partial.calls.length,2)
  for(const data of [{share_code:'different'},{share_duration:-1},{receive_code:'other'}]){
    const stale=fixture('pan115',[{state:true,data:{share_code:'abc'}},{state:true,data}])
    await assert.rejects(stale.drive.share(rows,'Ab12',1),/已创建/)
    assert.equal(stale.calls.length,2)
  }
})
test('Batch actions keep the full list and the destination for 115 and Baidu',async()=>{
  const rows=[{id:'3',name:'photos',folder:true},{id:'9',name:'a.png'}]
  const pan=fixture('pan115',[{state:true,cid:'12',data:[],count:0},{state:true},{state:true},{state:true}])
  await pan.drive.move(rows,'12')
  await pan.drive.remove(rows)
  await pan.drive.receive(rows,'abc','A123','13')
  assert.equal(pan.calls[0].method,'GET')
  assert.equal(pan.calls[0].url.searchParams.get('cid'),'12')
  assert.deepEqual(Object.fromEntries(pan.calls[1].body),{'fid[0]':'3','fid[1]':'9',pid:'12'})
  assert.equal(pan.calls[2].body.get('fid[1]'),'9')
  assert.equal(pan.calls[3].body.get('cid'),'13')
  const info=rows.map(f=>({path:'/source/'+f.name,server_filename:f.name,fs_id:f.id,isdir:f.folder?1:0,size:0}))
  const target={path:'/target',fs_id:'12345678901234567890',isdir:1,server_filename:'target'}
  const baidu=fixture('baidu',[{errno:0,info},{errno:0,info:[target]},{errno:0},{errno:0,info},{errno:0}],'BDUSS=fixture')
  const paths=info.map(baiduItem)
  await baidu.drive.move(paths,'/target',target.fs_id)
  await baidu.drive.remove(paths)
  assert.deepEqual(JSON.parse(baidu.calls[2].body.get('filelist')),paths.map(f=>({path:f.id,newname:f.name,dest:'/target'})))
  assert.deepEqual(JSON.parse(baidu.calls[4].body.get('filelist')),paths.map(f=>f.id))
})

test('115 confirms folder creation and does not move to a missing or changed destination',async()=>{
  for(const receipt of [{},{cid:0},{cid:'5'},{cid:6,pid:7},{data:{cid:'6',cname:'different'}}]){
    const x=fixture('pan115',[{state:true,...receipt}])
    await assert.rejects(x.drive.writeName('5','docs'),/未确认/)
    assert.equal(x.calls.length,1)
  }
  const created=fixture('pan115',[{state:true,data:{cid:'6',cname:'docs'}}])
  await created.drive.writeName('5','docs')
  assert.equal(created.calls.length,1)
  for(const bad of [{cid:'7',data:[]},{cid:'6',count:1,data:[]},{state:false}]){
    const x=fixture('pan115',[{state:true,...bad}])
    await assert.rejects(x.drive.move([{id:'5',folder:true}],'6'))
    assert.deepEqual(x.calls.map(c=>c.method),['GET'])
  }
})

const diskFixture=Object.freeze({fs_id:'90071992547409937',path:'/photo.jpg',server_filename:'photo.jpg',isdir:0,size:41})
const fileCdn='https://file.baidupcs.com/direct?ticket=fixture'
const diskLogin='BDUSS=guest-fixture; STOKEN=token-fixture; unrelated=omit'
test('Baidu resolves a personal 64-bit ID to the exact file and follows only scoped HTTPS redirects',async()=>{
  const s=fixture('baidu',[
    '{"errno":0,"list":[{"fs_id":90071992547409937,"server_filename":"photo.jpg","size":41,"path":"/photo.jpg","isdir":0,"thumbs":{"url3":"https://example.org/a","url1":"https://thumbnail.baidupcs.com/preview"}}]}',
    {errno:0,info:[{...diskFixture,dlink:'https://d.pcs.baidu.com/start'}]},
    {http:302,headers:{Location:[fileCdn]}},
    {http:200,headers:{'Content-Length':'41'}}
  ],diskLogin)
  const [item]=await s.drive.list('0')
  assert.equal(item.thumbnail,'https://thumbnail.baidupcs.com/preview')
  const source=await s.drive.direct(item)
  const direct=source.url
  assert.equal(direct,fileCdn)
  assert.equal(source.bytes,41)
  assert.deepEqual(source.headers,s.drive.downloadHeaders(direct))
  assert.ok(s.checks.every(x=>x.source===diskLogin && x.url==='https://pan.baidu.com/api/'))
  assert.equal(s.calls[1].url.pathname,'/api/filemetas')
  assert.deepEqual(JSON.parse(s.calls[1].url.searchParams.get('fsids')),[diskFixture.fs_id])
  assert.equal(s.calls[1].url.searchParams.get('dlink'),'1')
  assert.equal(s.calls[1].url.searchParams.get('clienttype'),'1')
  assert.equal(s.calls[1].url.searchParams.get('bdstoken'),createHash('md5').update('guest-fixture').digest('hex'))
  assert.deepEqual(s.calls.map(r=>r.method),['GET','GET','HEAD','HEAD'])
  assert.equal(s.drive.downloadHeaders(direct).Cookie,'BDUSS=guest-fixture; STOKEN=token-fixture')
  assert.equal(s.drive.downloadHeaders(direct)['Accept-Encoding'],'identity')
  assert.deepEqual(s.drive.downloadHeaders('https://file.baidupcs.com/arbitrary'),{})
  assert.deepEqual(s.drive.downloadHeaders('https://example.org/'),{})
  s.drive.close()
  assert.deepEqual(s.drive.downloadHeaders(direct),{})
})

test('Baidu upgrades absent list size only from the matching, exact personal file metadata',async()=>{
  const base={errno:0,list:[{...diskFixture,size:undefined}]}
  const info={...diskFixture,size:'41',dlink:fileCdn}
  const s=fixture('baidu',[base,{errno:0,info:[info]},
    {http:200,headers:{'content-length':'41'}}],diskLogin)
  const [item]=await s.drive.list('0')
  assert.equal(item.exactBytes,false)
  assert.equal(item.bytes,0)
  const source=await s.drive.direct(Object.freeze(item))
  assert.equal(source.url,fileCdn)
  assert.equal(source.bytes,41)
  assert.deepEqual(source.headers,s.drive.downloadHeaders(fileCdn))
  assert.deepEqual(s.calls.map(call=>call.method),['GET','GET','HEAD'])
  const changed=fixture('baidu',[base,{errno:0,info:[info]},
    {http:200,headers:{'content-length':'42'}}],diskLogin)
  await assert.rejects(changed.drive.direct((await changed.drive.list('0'))[0]),/大小已变化/)
  assert.deepEqual(changed.drive.downloadHeaders(fileCdn),{})
  for(const patch of [{path:undefined},{path:'/other'},{fs_id:'3'},{isdir:undefined},{isdir:'false'},{isdir:true},{isdir:1},
    {server_filename:'another.bin'},{errno:-9},{state:false},{size:undefined},{size:null},{size:false},
    {size:' '},{size:'4.1e1'},{size:'41.0'},{size:'0x29'},{size:'-1'},{size:4.1},{size:'9007199254740992'}]){
    const x=fixture('baidu',[base,{errno:0,info:[{...info,...patch}]},{http:200}],diskLogin)
    await assert.rejects(x.drive.direct((await x.drive.list('0'))[0]),/刷新目录/,JSON.stringify(patch))
    assert.equal(x.calls.length,2)
    assert.deepEqual(x.drive.downloadHeaders(fileCdn),{})
  }
})

test('Baidu treats an explicit zero as exact and rejects conflicting metadata or object length',async()=>{
  const read=(listed,meta,head)=>fixture('baidu',[{errno:0,list:[{...diskFixture,size:listed}]},
    {errno:0,info:[{...diskFixture,size:meta,dlink:fileCdn}]},{http:200,headers:{'content-length':head}}],diskLogin)
  for(const [listed,meta,head] of [[0,'0','0'],['0',undefined,'0'],[undefined,0,'0'],[41,undefined,'41']]){
    const s=read(listed,meta,head)
    const [item]=await s.drive.list('0')
    assert.equal(item.exactBytes===false,listed===undefined)
    assert.equal((await s.drive.direct(item)).bytes,Number(head))
  }
  for(const [listed,meta,head,n] of [[0,41,'41',2],['0',0,'41',3],[undefined,'0','41',3],
    [41,'4.1e1','41',2],['0',null,'0',2]]){
    const s=read(listed,meta,head)
    await assert.rejects(s.drive.direct((await s.drive.list('0'))[0]),/刷新目录/)
    assert.equal(s.calls.length,n)
  }
  for(const listed of ['9007199254740992','41.0','0x29',true,-1]){
    const [item]=await read(listed,'41','41').drive.list('0')
    assert.equal(item.exactBytes,false)
    assert.equal(item.bytes,0)
  }
})

test('Baidu share probes can still use zero to represent a size the provider omitted',async()=>{
  const s=fixture('baidu',[{http:200,headers:{'content-length':'41'}}])
  const content=new s.content()
  assert.equal(await content.resolve(fileCdn,0,{},'photo.jpg',async()=>{}),fileCdn)
  assert.equal(s.calls[0].method,'HEAD')
  assert.deepEqual(s.calls[0].headers,{})
})

test('Baidu ignores unsupported transfer locations and rejects stale IDs, changed sizes or off-site redirects',async()=>{
  const base={errno:0,list:[diskFixture]}
  const good={...diskFixture,dlink:fileCdn}
  const s=fixture('baidu',[base,{errno:0,info:[diskFixture]},
    {urls:[{url:'https://cdn.baidupcs.com/encrypted',encrypt:'1'},{url:'https://foreign.invalid/'},{url:fileCdn}]},
    {http:405}],diskLogin)
  const [item]=await s.drive.list('0')
  assert.equal((await s.drive.direct(item)).url,fileCdn)
  assert.equal(s.calls[2].url.origin,'https://d.pcs.baidu.com')
  assert.equal(s.calls[2].url.searchParams.get('path'),diskFixture.path)
  for(const replacement of [{fs_id:'1'},{size:40},{path:'/other'},{isdir:1},
    {dlink:'https://file.baidupcs.com.evil.invalid/x'},{dlink:'https://a@d.pcs.baidu.com/file'}]){
    const x=fixture('baidu',[base,{errno:0,info:[{...good,...replacement}]}],diskLogin)
    await assert.rejects(x.drive.direct((await x.drive.list('0'))[0]))
    assert.equal(x.calls.length,2)
  }
  for(const reply of [{http:302,headers:{Location:'https://example.org/wrong'}},
    {http:200,headers:{'content-length':'500'}},{http:401},{http:429}]){
    const x=fixture('baidu',[base,{errno:0,info:[good]},reply],diskLogin)
    await assert.rejects(x.drive.direct((await x.drive.list('0'))[0]))
    assert.equal(x.calls.length,3)
    assert.deepEqual(x.drive.downloadHeaders(fileCdn),{})
  }
  for(const [platform,code] of [['baidu',-6],['pan115',99]]){
    await assert.rejects(fixture(platform,[{errno:code}]).drive.connect(),/已过期/)
  }
})

test('Baidu personal files reject sign-in, captcha and preview links on every hop and HTML/JSON errors',async()=>{
  const base={errno:0,list:[diskFixture]}
  const receipt=dlink=>({errno:0,info:[{...diskFixture,dlink}]})
  for (const bad of ['https://pan.baidu.com/verify','https://file.baidupcs.com/preview?id=2',
    'https://thumbnail.baidupcs.com/object','https://d.pcs.baidu.com/file?vcode=x',
    'https://pan.baidu.com/product/%63aptcha','https://file.baidupcs.com/api?bduss=x']) {
    for (const redirected of [true,false]) {
      const s=fixture('baidu',[base, receipt(redirected?fileCdn:bad),
        ...(redirected?[{http:302,headers:{location:bad}}]:[]), {http:200}],diskLogin)
      await assert.rejects(s.drive.direct((await s.drive.list('0'))[0]))
      assert.equal(s.calls.length,redirected?3:2)
      assert.deepEqual(s.drive.downloadHeaders(bad),{})
    }
  }
  for (const mime of ['text/html; charset=UTF-8','application/json','application/problem+json','application/xhtml+xml']) {
    const s=fixture('baidu',[base, receipt(fileCdn), {http:200,headers:{'Content-Type':mime, 'Content-Length':'41'}}],diskLogin)
    await assert.rejects(s.drive.direct((await s.drive.list('0'))[0]))
    assert.deepEqual(s.drive.downloadHeaders(fileCdn),{})
  }
})

test('Baidu checks for an account change before following an authorized redirect',async()=>{
  const s=fixture('baidu',[{errno:0,list:[diskFixture]},
    {errno:0,info:[{...diskFixture,dlink:fileCdn}]},
    state=>{state.cookie='BDUSS=other';return {http:302,headers:{Location:'https://d.pcs.baidu.com/next'}}},
    {http:200}])
  s.cookie=diskLogin
  await assert.rejects(s.drive.direct((await s.drive.list('0'))[0]), /登录状态已改变/)
  assert.equal(s.calls.length,3)
  assert.deepEqual(s.drive.downloadHeaders('https://d.pcs.baidu.com/next'),{})
})

test('switching away and back invalidates an earlier Baidu transfer and its headers',async()=>{
  const base=[{errno:0,list:[diskFixture]},{errno:0,info:[{...diskFixture,dlink:fileCdn}]}]
  const old=fixture('baidu',[...base,state=>{
    state.version+=2
    return {http:302,headers:{location:'https://d.pcs.baidu.com/next'}}
  },{http:200}],diskLogin)
  await assert.rejects(old.drive.direct((await old.drive.list('0'))[0]))
  assert.equal(old.calls.length,3)
  const fresh=fixture('baidu',[...base,{http:200}],diskLogin)
  const direct=(await fresh.drive.direct((await fresh.drive.list('0'))[0])).url
  assert.ok(fresh.drive.downloadHeaders(direct).Cookie)
  fresh.version+=2
  assert.deepEqual(fresh.drive.downloadHeaders(direct),{})
})

test('Baidu keeps matching raw HTML/JSON attachments but never a problem document',async()=>{
  for (const [name,mime,allowed] of [['doc.html','text/html',true],['item.json','application/json',true],
    ['doc.html','application/problem+json',false],['item.json','text/html',false]]) {
    const item={...diskFixture,server_filename:name,path:'/'+name}
    const s=fixture('baidu',[{errno:0,list:[item]},{errno:0,info:[{...item,dlink:fileCdn}]},
      {http:200,headers:{'content-type':mime,'content-length':'41','content-disposition':'attachment'}}],diskLogin)
    const request=s.drive.direct((await s.drive.list('0'))[0])
    if (allowed) assert.equal((await request).url,fileCdn)
    else await assert.rejects(request)
  }
})

test('Baidu folder identity survives exact integer parsing for a resumed upload',async()=>{
  const s=fixture('baidu',['{"errno":0,"list":[{"path":"/docs","fs_id":9876543210123456789,"server_filename":"docs","isdir":1}]}'])
  const [folder]=await s.drive.list('0')
  assert.equal(folder.id,'/docs')
  assert.equal(folder.folder,true)
  assert.equal(folder.grant,'9876543210123456789')
})

test('Baidu checks the selected destination fs_id, path and directory type on create and move',async()=>{
  const folder={path:'/target',fs_id:'315',isdir:1,server_filename:'target'}
  const file={path:'/a',fs_id:'17',isdir:0,server_filename:'a',size:5}
  for(const bad of [{fs_id:'319'},{path:'/other'},{isdir:0},{server_filename:'other'}]) {
    for(const op of ['mkdir','move']){
      const replies=op==='move'?[{errno:0,info:[file]}]:[]
      const s=fixture('baidu',[...replies,{errno:0,info:[{...folder,...bad}]}],'BDUSS=fixture')
      await assert.rejects(op==='move'?s.drive.move([baiduItem(file)],'/target','315'):
        s.drive.writeName('/target','nested',undefined,'315'),/已变化/)
      assert.ok(s.calls.every(c=>c.url.pathname.endsWith('/filemetas')))
    }
  }
})

test('Baidu uses a bounded native login listing and restarts the entire list in web mode only for an explicit login rejection',async()=>{
  const first=Array.from({length:100},(_,i)=>({path:'/entry'+i,fs_id:String(i+1),server_filename:'entry'+i,isdir:1}))
  const fresh={path:'/fresh',fs_id:'101',server_filename:'fresh',size:'42',isdir:0}
  const boot=fixture('baidu',[{errno:0,list:first}],diskLogin)
  assert.equal((await boot.drive.list('0',true)).length,100)
  assert.equal(boot.calls.length,1)
  for(const rejection of [{errno:-6},{http:401}]){
    const s=fixture('baidu',[{errno:0,list:first},rejection,{errno:0,list:[fresh]}],diskLogin)
    const rows=await s.drive.list('0')
    assert.deepEqual(rows.map(f=>f.id),['/fresh'])
    const [one,two,fallback]=s.calls
    assert.equal(one.url.searchParams.get('start'),'0')
    assert.equal(two.url.searchParams.get('start'),'100')
    assert.equal(two.url.searchParams.get('limit'),'100')
    assert.equal(two.url.searchParams.get('clienttype'),'1')
    assert.ok(two.url.searchParams.has('bdstoken'))
    assert.equal(fallback.url.searchParams.get('web'),'1')
    assert.equal(fallback.url.searchParams.get('page'),'1')
    assert.equal(fallback.url.searchParams.has('bdstoken'),false)
    assert.equal(fallback.url.searchParams.has('start'),false)
    assert.ok(s.calls.every(c=>c.url.origin==='https://pan.baidu.com'&&c.url.pathname==='/api/list'&&c.headers.Cookie===diskLogin))
  }
})

test('Baidu directory fallback never retries denials, failures or a switched account',async()=>{
  for(const reply of [{errno:-9},{errno:0},{http:403},{http:429},{http:503},s=>{s.version++;return {errno:-6}}]){
    const s=fixture('baidu',[reply,{errno:0,list:[]}],diskLogin)
    await assert.rejects(s.drive.list('0'))
    assert.equal(s.calls.length,1)
  }
  const expired=fixture('baidu',[{errno:-6},{errno:-6}],diskLogin)
  await assert.rejects(expired.drive.list('0'),/登录已过期/)
  assert.equal(expired.calls.length,2)
})

test('a Baidu copy accepts content_md5 only from the selected path and original fs_id',async()=>{
  const digest='1234567890abcdef1234567890abcdef'
  for(const content_md5 of [undefined,digest.toUpperCase(),[digest]]){
    const detail={...baiduFile,md5:digest,content_md5}
    const s=fixture('baidu',[{errno:0,list:[detail]},{errno:0,info:[detail]}],'BDUSS=synthetic')
    const [item]=await s.drive.list('0')
    assert.equal(item.md5,undefined)
    assert.equal(await s.drive.transferMd5(item),typeof content_md5==='string'?digest:'')
    assert.equal(s.calls[1].url.searchParams.get('dlink'),'1')
    assert.equal(s.calls.length,2)
  }
  const s=fixture('baidu',[{errno:0,list:[baiduFile]},
    {errno:0,info:[{...baiduFile,fs_id:'22',content_md5:digest}]}],'BDUSS=synthetic')
  await assert.rejects(s.drive.transferMd5((await s.drive.list('0'))[0]),/变化/)
})
