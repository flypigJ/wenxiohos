import {test} from 'node:test'
import {createHash} from 'node:crypto'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const source = ['Files.ts','ContentLinks.ts','ShareCapabilities.ts','BaiduContent.ets','CookieDrive.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const build = new Function('accountCookie','rcp','hash','util',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn CookieDrive')
function fixture(platform,replies,pinned){
  const state={cookie:'mock',calls:[],checks:[]}
  const Drive=build(async (url,source)=>{state.checks.push({url,source});return source ?? state.cookie},{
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
    {generateRandomUUID:()=> 'e99a367c-f3ff-4e82-8f80-7def97c3d020', TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}}})
  state.drive=new Drive(platform,pinned)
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

test('Baidu posts one protected share for exact paths and refuses unstable or mismatched receipts',async()=>{
  const rows=[{id:'/课程/A & B.mp4'},{id:'/课程/材料',folder:true}]
  const reply={errno:0,shorturl:'https://pan.baidu.com/s/1fixture'}
  const s=fixture('baidu',[reply],'BDUSS=synthetic')
  assert.equal(await s.drive.share(rows,'x3Y7',30),reply.shorturl+' 提取码：x3Y7')
  assert.equal(s.calls.length,1)
  const [req]=s.calls
  assert.equal(req.method,'POST')
  assert.equal(req.url.origin+req.url.pathname,'https://pan.baidu.com/share/pset')
  assert.doesNotMatch(req.url.href,/x3Y7|synthetic/)
  assert.deepEqual(Object.fromEntries(req.body),{path_list:JSON.stringify(rows.map(row=>row.id)),schannel:'4',
    channel_list:'[]',period:'30',pwd:'x3Y7'})
  for(const patch of [{shorturl:'https://pan.baidu.com.evil/s/1fake'},{errno:115},{pwd:'wrong'},{period:0},
    {path_list:['/other']},{schannel:0},{errno:-6},{http:503},{shorturl:'https://pan.baidu.com/s/1a?token=secret'}]){
    const fail=fixture('baidu',[{...reply,...patch}],'BDUSS=synthetic')
    await assert.rejects(fail.drive.share(rows,'x3Y7',30))
    assert.equal(fail.calls.length,1)
  }
  for(const bad of ['', '/', '/a/../b','/a//b','/folder/', 'relative','/a\\b']){
    const reject=fixture('baidu',[],'BDUSS=synthetic')
    await assert.rejects(reject.drive.share([{id:bad}],'x3Y7',1))
    assert.equal(reject.calls.length,0)
  }
})

test('a late response after a browser account switch cannot be copied or drive a 115 update',async()=>{
  for(const platform of ['pan115','baidu']){
    const s=fixture(platform,[state=>{
      state.cookie='BDUSS=other'
      return platform==='baidu'?{errno:0,shorturl:'https://pan.baidu.com/s/1s'}:{state:true,data:{share_code:'id'}}
    }])
    s.cookie='BDUSS=fixture'
    await assert.rejects(s.drive.share([{id:platform==='baidu'?'/x':'4'}],'Bd12',1))
    assert.equal(s.calls.length,1)
  }
})

test('Baidu uses exact parent and refuses a changed identity before mutation',async()=>{
  const s=fixture('baidu',[{errno:0,list:[{path:'/a/test',server_filename:'test',isdir:0,size:5}]},{errno:0}])
  const [row]=await s.drive.list('/a')
  await s.drive.move([row],'0')
  assert.deepEqual(JSON.parse(s.calls[1].body.get('filelist')),[{path:'/a/test',dest:'/',newname:'test'}])
  s.cookie='other'
  await assert.rejects(s.drive.remove([row]),/登录/)
  assert.equal(s.calls.length,2)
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
  const pan=fixture('pan115',[{state:true},{state:true},{state:true}])
  await pan.drive.move(rows,'12')
  await pan.drive.remove(rows)
  await pan.drive.receive(rows,'abc','A123','13')
  assert.deepEqual(Object.fromEntries(pan.calls[0].body),{'fid[0]':'3','fid[1]':'9',pid:'12'})
  assert.equal(pan.calls[1].body.get('fid[1]'),'9')
  assert.equal(pan.calls[2].body.get('cid'),'13')
  const baidu=fixture('baidu',[{errno:0},{errno:0}])
  const paths=rows.map(f=>({...f,id:'/source/'+f.name}))
  await baidu.drive.move(paths,'/target')
  await baidu.drive.remove(paths)
  assert.deepEqual(JSON.parse(baidu.calls[0].body.get('filelist')),paths.map(f=>({path:f.id,newname:f.name,dest:'/target'})))
  assert.deepEqual(JSON.parse(baidu.calls[1].body.get('filelist')),paths.map(f=>f.id))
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
  const direct=await s.drive.direct(item)
  assert.equal(direct,fileCdn)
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

test('Baidu ignores unsupported transfer locations and rejects stale IDs, changed sizes or off-site redirects',async()=>{
  const base={errno:0,list:[diskFixture]}
  const good={...diskFixture,dlink:fileCdn}
  const s=fixture('baidu',[base,{errno:0,info:[diskFixture]},
    {urls:[{url:'https://cdn.baidupcs.com/encrypted',encrypt:'1'},{url:'https://foreign.invalid/'},{url:fileCdn}]},
    {http:405}],diskLogin)
  const [item]=await s.drive.list('0')
  assert.equal(await s.drive.direct(item),fileCdn)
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

test('Baidu folder identity survives exact integer parsing for a resumed upload',async()=>{
  const s=fixture('baidu',['{"errno":0,"list":[{"path":"/docs","fs_id":9876543210123456789,"server_filename":"docs","isdir":1}]}'])
  const [folder]=await s.drive.list('0')
  assert.equal(folder.id,'/docs')
  assert.equal(folder.folder,true)
  assert.equal(folder.grant,'9876543210123456789')
})
