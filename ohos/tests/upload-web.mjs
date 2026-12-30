// Real form/PUT serializers and web-drive account logic, in-memory fixtures.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const names=['Files.ts','ContentLinks.ts','WebDisk.ets','CookieDrive.ets','AccountCookies.ets','uploads/UploadParts.ts',
  ...['UploadFile','UploadGrant','UploadSession','WebUpload','PersonalUpload'].map(name=>'uploads/'+name+'.ets')]
const code=names.map(name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const build=new Function('rcp','fs','hash','cryptoFramework','deviceInfo','util','accountCookie','extension','mimeOf',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {UploadFile,UploadSession,sendFile}')
const md5=data=>createHash('md5').update(data).digest('hex')
const uri='https://upload.ctfile.com/upload?ticket=storage-only'
function web(platform,opts={}) {
  const ct=platform==='ctfile'
  const pan=platform==='pan115'
  const cookie=pan?'UID=fixture; CID=personal-cookie; SEID=secret':ct?'ctfile_session=personal-cookie':'ylogin=1234; phpdisk_info=personal-cookie'
  const contents=Buffer.alloc(1000123,5)
  contents.fill(3,1000000)
  const stat={ino:1n,mtimeNs:1n,ctimeNs:2n,location:1,isFile:()=>true,mtime:5,size:contents.length}
  const state={active:true,files:[],folders:[],transfers:0,requests:[],bytes:0}
  const fs={stat:async()=>({...stat}),read:async(fd,buffer,{offset,length})=>{
    new Uint8Array(buffer).set(contents.subarray(offset,offset+length));return length
  }}
  const project={createHash:name=>{
    const value=createHash(name)
    return {update:buf=>value.update(Buffer.from(buf)),digest:()=>value.digest('hex')}
  }}
  async function read(value) {
    const chunks=[]
    if(value.content)chunks.push(Buffer.from(value.content))
    else for(;;){
      const part=await value(65536)
      if(!part.byteLength)break
      chunks.push(Buffer.from(part))
      if(opts.truncated)break
      if(opts.changeAccount)state.active=false
    }
    state.bytes=Buffer.concat(chunks).length
    return Buffer.concat(chunks)
  }
  function api(req) {
    if(pan) {
      assert.equal(req.url.origin,'https://webapi.115.com')
      assert.equal(req.headers.Cookie,cookie)
      if(req.url.pathname==='/files/add'){
        assert.equal(new URLSearchParams(req.body).get('pid'),'4')
        state.folders.push({cid:'7',n:'child'})
        return {state:true,cid:'7'}
      }
      assert.equal(req.url.pathname,'/files')
      const data=state.files.concat(state.folders)
      return {state:true,count:data.length,cid:'4',data}
    }
    if(ct) {
      const payload=JSON.parse(req.body)
      const path=req.url.pathname
      assert.equal(req.url.origin,'https://api.ctfile.com')
      if(path==='/v4/user/auth/exchange-token'){
        assert.deepEqual(payload,{rotate_token:false})
        assert.equal(req.headers.Cookie,cookie)
        return {code:200,data:{token:'session-secret',userid:'owner'}}
      }
      assert.equal(req.headers.Cookie,undefined)
      assert.equal(req.headers.Authorization,'Bearer session-secret')
      if(path==='/v4/workspace/manage/list')return {code:200,data:{workspaces:[
        {id:opts.changed?'12':'11',owner_id:opts.foreign?'another':'owner',is_default:true,can_write:!opts.readOnly}
      ]}}
      assert.equal(payload.workspace_id,'11')
      assert.equal(payload.folder_id,'d4')
      if(path==='/v4/file/browse/list') {
        const results=state.files.concat(state.folders)
        return {code:200,data:{totalNum:results.length,results}}
      }
      if(path==='/v4/file/manage/create-folder'){
        state.folders.push({name:'child',fid:'d7'})
        return {code:200,data:{folder_id:'d7'}}
      }
      assert.equal(path,'/v4/file/manage/upload')
      assert.equal(payload.checksum,md5(contents.subarray(0,1000000)))
      assert.equal(payload.size,contents.length)
      assert.equal(payload.path,'sample.txt')
      return {code:200,data:{file_name:'sample.txt',exists:0,uploadUrl:opts.url??uri}}
    }
    assert.equal(req.url.origin,'https://pc.woozooo.com')
    assert.equal(req.headers.Cookie,cookie)
    assert.equal(req.url.pathname,'/doupload.php')
    const data=new URLSearchParams(req.body)
    if(data.get('task')==='2'){
      state.folders.push({name:'child',fol_id:'7'})
      return {zt:1,text:'7'}
    }
    if(data.get('task')==='47')return {zt:1,text:state.folders}
    assert.equal(data.get('task'),'5')
    assert.equal(data.get('folder_id'),'4')
    return {zt:1,text:data.get('pg')==='1'?state.files:[]}
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body})}},
    MultipartForm:class {constructor(fields){this.fields=fields}},
    createSession:({requestConfiguration:config})=>({
      async fetch(req){
        assert.equal(config.transfer.autoRedirect,false)
        state.requests.push(req)
        if(!req.destination)return {statusCode:200,toString:()=>JSON.stringify(api(req))}
        if(pan&&req.url.origin==='https://uplb.115.com') {
          assert.equal(req.url.pathname,'/3.0/sampleinitupload.php')
          assert.equal(req.method,'POST')
          assert.equal(req.headers.Cookie,cookie)
          assert.equal(new URLSearchParams(req.body).get('target'),'U_1_4')
          const policy={host:opts.url??'https://bucket.oss-cn-shenzhen.aliyuncs.com',object:'target',
            accessid:opts.leak?'personal-cookie':'ephemeral',signature:opts.missing?'':'signed',policy:'job-grant',callback:'service-callback'}
          req.destination(new TextEncoder().encode(JSON.stringify(policy)).buffer)
          return {statusCode:200,headers:{}}
        }
        state.transfers++
        let response
        if(pan) {
          assert.equal(req.method,'POST')
          assert.equal(req.url.origin,'https://bucket.oss-cn-shenzhen.aliyuncs.com')
          assert.equal(req.headers.Cookie,undefined)
          assert.equal(req.headers.Authorization,undefined)
          assert.equal(req.body.fields.callback,'service-callback')
          assert.ok(!JSON.stringify(req.body.fields).includes('personal-cookie'))
          const bytes=await read(req.body.fields.file.contentOrPath)
          if(!opts.truncated)assert.ok(bytes.equals(contents))
          state.files.push({fid:'77',n:'sample.txt',s:contents.length})
          response={state:true,data:{file_id:opts.mismatch?'78':'77'}}
        } else if(ct) {
          assert.equal(req.method,'PUT')
          assert.equal(req.url.origin,'https://upload.ctfile.com')
          assert.equal(req.headers.Authorization,undefined)
          assert.equal(req.headers.Cookie,undefined)
          assert.equal(req.headers['Content-Length'],String(contents.length))
          assert.equal(req.url.searchParams.get('path'),'sample.txt')
          assert.equal(req.url.searchParams.get('ticket'),'storage-only')
          assert.equal(req.url.searchParams.get('contentlength'),String(contents.length))
          assert.match(req.url.searchParams.get('hash'),/^[a-f0-9]{32}$/)
          const bytes=await read(req.body)
          if(!opts.truncated)assert.ok(bytes.equals(contents))
          state.files.push({fid:'f7',name:'sample.txt',size:contents.length})
          response={code:200,name:'sample.txt',size:contents.length,id:opts.mismatch?8:7,message:'upload complete'}
        } else {
          assert.equal(req.method,'POST')
          assert.equal(req.url.href,'https://pc.woozooo.com/html5up.php')
          assert.equal(req.headers.Cookie,cookie)
          const fields=req.body.fields
          assert.equal(fields.folder_id_bb_n,'4')
          assert.equal(fields.upload_file.remoteFileName,'sample.txt')
          if(!opts.old)assert.equal(config.transfer.httpVersionSelectCallback(req.url),'1.1')
          const bytes=await read(fields.upload_file.contentOrPath)
          if(!opts.truncated)assert.ok(bytes.equals(contents))
          state.files.push({name_all:'sample.txt',id:'7',size:'0.95 M'})
          response={zt:1,text:[{id:opts.mismatch?'8':'7',name_all:'sample.txt'}]}
        }
        if(opts.failed)response.success=false
        if(opts.errno)response.errno=99
        if(opts.timeout)throw new Error('lost submission')
        req.destination(new TextEncoder().encode(opts.challenge?'<html>verify</html>':JSON.stringify(response)).buffer)
        return {statusCode:opts.redirect?307:opts.accepted?202:200,headers:{}}
      },close(){},cancel(){}
    })
  }
  const {UploadFile,UploadSession,sendFile}=build(rcp,fs,project,{createRandom:()=>({generateRandomSync:n=>({data:new Uint8Array(n)})})},
    {sdkApiVersion:opts.old?18:26},{TextDecoder:{create:()=>({decodeToString:v=>new TextDecoder().decode(v)})}},
    async()=>cookie,()=>'.txt',()=>'text/plain')
  const session=new UploadSession(platform,pan?'4':ct?'d4':'d:4',cookie,()=>state.active,ct?'11':'')
  const file=new UploadFile({name:'sample.txt',fd:1},stat,()=>session.check(),()=>{})
  state.session=session
  state.run=()=>sendFile(session,file,cookie)
  return state
}

for (const platform of ['ctfile','lanzou','pan115']) {
  test(platform+' sends a complete payload with its own grant and confirms the exact new file ID',async()=>{
    const s=web(platform)
    assert.equal(await s.run(),platform==='pan115'?'77':platform==='ctfile'?'f7':'f:7')
    assert.equal(s.bytes,1000123)
    assert.equal(s.transfers,1)
    const folder=web(platform)
    assert.equal((await folder.session.directory('child','')).id,platform==='pan115'?'7':platform==='ctfile'?'d7':'d:7')
  })
  test(platform+' never accepts wrong IDs, early stream termination or a switched owner',async()=>{
    for(const opt of ['mismatch','truncated','changeAccount','failed','errno','timeout','redirect','accepted']){
      const s=web(platform,{[opt]:true})
      await assert.rejects(s.run(),/receipt|account|network|refused|host/)
      assert.equal(s.transfers,1)
      assert.equal(s.session.submitted,true)
    }
  })
}
test('CTFile binds the exact owned workspace and never follows arbitrary PUT URLs',async()=>{
  for(const properties of [{changed:true},{foreign:true},{readOnly:true},{url:'https://upload.ctfile.com.evil.invalid/u'},
    {url:uri+'&token=session-secret'},{url:uri+'&q=personal-cookie'},{url:uri+'&path=other'}]){
    const s=web('ctfile',properties)
    await assert.rejects(s.run(),/space|host/)
    assert.equal(s.transfers,0)
  }
})
test('Lanzou uses an in-memory form for bounded API 18 uploads, stops at a web challenge without retries',async()=>{
  assert.equal(await web('lanzou',{old:true}).run(),'f:7')
  const challenged=web('lanzou',{challenge:true})
  await assert.rejects(challenged.run(),/reply/)
  assert.equal(challenged.transfers,1)
})

test('115 refuses a missing grant or arbitrary object host and never reuses a browser cookie on storage',async()=>{
  for (const opts of [{missing:true},{leak:true},{url:'https://bucket.oss-cn-test.aliyuncs.com.evil.invalid'},
    {url:'https://oss.invalid/object'},{url:'https://bucket.oss-cn-test.aliyuncs.com/private'}]) {
    const s=web('pan115',opts)
    await assert.rejects(s.run(),/reply|host/)
    assert.equal(s.transfers,0)
  }
})
