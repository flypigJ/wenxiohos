// Synthetic personal-space responses only. The real drive, upload session,
// multipart assembly and final directory confirmation run without a network.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import { woHash } from './support/wopan-hash.mjs'
import {loadDrive} from './support/drive.mjs'

const part=8*1024*1024
const endpoint='https://tjupload.pan.wo.cn/openapi/client/upload2C'
const region='https://hyupload.pan.wo.cn'
const login={platform:'wopan',access:'fixture-session',cookie:false,device:'test',subject:'user',client:'web'}
const tag='fixture-envelope:'

function fixture(o={}) {
  const name='笔记 A.txt', size=o.size??23
  const row={id:'entry',type:1,name,size,fid:'storage-only',...o.directory}
  const s={requests:[],ops:[],parts:[],reads:[],reported:[],files:o.exists?[row]:[],active:true}
  const wrap=data=>({STATUS:200,RSP:{RSP_CODE:'0000',DATA:data}})
  class DriveTransport {
    async send(call){
      const data=JSON.parse(call.body)
      const key=data.header.key
      const opts=JSON.parse(data.body.param.slice(tag.length))
      s.ops.push(key)
      assert.equal(call.path,'/wohome/dispatcher')
      assert.equal(call.headers.Accesstoken,login.access)
      switch(key){
        case 'GetZoneInfo':return wrap({url:o.zone??region})
        case 'ClassifyRule':return wrap({fileTypes:o.noType?{}:{txt:{type:3}}})
        case 'QueryAllFiles':
          assert.equal(opts.spaceType,'0')
          return wrap({files:s.files})
        case 'FamilyUserCurrentEncode':return wrap({defaultHomeId:'family'})
        case 'CreateDirectory':{
          const {parentDirectoryId,directoryName}=opts
          assert.equal(parentDirectoryId,'0')
          assert.equal(opts.familyId,'family')
          assert.equal(opts.spaceType,'0')
          const dir={name:directoryName,id:'sub',type:0}
          s.files.push(dir)
          return wrap({id:'sub',directoryName:o.wrongFolder?'changed':directoryName,parentDirectoryId})
        }
        default:throw new Error('unexpected operation '+key)
      }
    }
    close(){}
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    MultipartForm:class {constructor(data){this.fields=data}},
    createSession:config=>({
      async fetch(req){
        s.requests.push({req,config})
        const {method,body}=req
        if(method==='HEAD'){
          if(o.offline)throw new Error('offline')
          return {statusCode:o.head??(o.redirect?307:204),headers:{}}
        }
        const f=body.fields
        s.parts.push(f)
        if(o.late)s.files=[row]
        if(o.logout)s.active=false
        if(o.lost)throw new Error('dropped')
        if(f.partIndex===f.totalPart&&!o.unlisted)s.files=[o.wrongSize?{...row,size:1}:row]
        const value=o.reply?.(f)??o.response??{code:'0000',data:{fid:'storage-only'}}
        req.destination(new TextEncoder().encode(o.raw??JSON.stringify(value)).buffer)
        return {statusCode:o.post??(o.moved?302:200),headers:{}}
      },close(){},cancel(){}
    })
  }
  const {UploadSession,sendFile}=loadDrive(['drives/Wopan.ets','uploads/UploadFile.ets',
    'uploads/WopanUpload.ets','uploads/UploadSession.ets','uploads/PersonalUpload.ets'],['UploadSession','sendFile'],{
    woHash,AccountStore:{active:()=>s.active?login:undefined,valid:x=>s.active&&x===login},
    DriveTransport,rcp,deviceInfo:{sdkApiVersion:26},woHeader:async(key,channel)=>({key,channel}),
    woEnvelope:async(source,access,encode)=>{assert.equal(access,login.access);assert.equal(encode,true);return tag+source}
  })
  const file={name,size,mime:'text/plain',checking(){},confirming(){},uploading(n){s.reported.push(n)},
    async unchanged(){if(o.changed)throw new Error('changed')},
    async read(offset,length){
      s.reads.push([offset,length])
      if(o.cancel)s.session.close()
      const out=new Uint8Array(o.short?length-1:length)
      out[0]=offset===0?10:20
      return out.buffer
    }}
  s.session=new UploadSession('wopan',o.parent??'0',login.access,()=>s.active)
  s.run=()=>sendFile(s.session,file,login.access)
  return s
}

test('Wopan probes without credentials; a failed probe falls back before bytes and confirms the listing id',async()=>{
  const s=fixture({size:part*2+37,offline:true})
  assert.equal(await s.run(),'entry')
  assert.deepEqual(s.reads,[[0,part],[part,part+37]])
  assert.equal(s.parts.length,2)
  assert.equal(s.requests[0].req.url,region+'/openapi/client/upload2C')
  assert.equal(s.requests[0].req.body,undefined)
  for(const {req,config} of s.requests){
    assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
    assert.ok(!JSON.stringify(req.headers).includes(login.access))
    if(req.method!=='HEAD')assert.equal(req.url,endpoint)
  }
  for(const [i,p] of s.parts.entries()){
    assert.equal(p.file.contentOrPath.content.byteLength,Number(p.partSize))
    assert.equal(new Uint8Array(p.file.contentOrPath.content)[0],i===0?10:20)
    assert.equal(p.file.remoteFileName,'笔记 A.txt')
    assert.match(p.uniqueId,/^\d{13}$/)
    assert.equal(p.uniqueId,s.parts[0].uniqueId)
    assert.equal(p.totalPart,'2')
    assert.equal(p.partIndex,String(i+1))
    assert.equal(p.accessToken,login.access)
    const data=JSON.parse(p.fileInfo.slice(tag.length))
    assert.equal(data.directoryId,'0')
    assert.equal(data.fileSize,part*2+37)
    assert.equal(data.spaceType,'0')
    assert.equal(data.fileType,'3')
    assert.match(data.batchNo,/^\d{14}$/)
  }
})

test('Wopan validates the zone before upload and never follows a redirect or replays a POST',async()=>{
  for(const zone of ['https://tjupload.pan.wo.cn.evil.test','http://tjupload.pan.wo.cn',
    'https://example@tjupload.pan.wo.cn','https://h5.pan.wo.cn','https://hyupload.pan.wo.cn/?token=private',{}]){
    const s=fixture({zone})
    await assert.rejects(s.run(),/host/)
    assert.equal(s.requests.length,0)
  }
  const wrong=fixture({redirect:true})
  await assert.rejects(wrong.run(),/host/)
  assert.equal(wrong.reads.length,0)
  for(const opts of [{lost:true},{moved:true},{response:{code:'0000',data:{success:false}}},
    {response:{code:'0000',fileSize:1}},{response:{code:'0000',data:{partIndex:'2'}}},{response:{code:'9'}}]){
    const s=fixture(opts)
    await assert.rejects(s.run())
    assert.equal(s.parts.length,1)
    assert.equal(s.session.submitted,true)
  }
})

test('Wopan checks new membership and exact size after a positive receipt',async()=>{
  const s=fixture({zone:'https://gxupload.pan.wo.cn',noType:true})
  assert.equal(await s.run(),'entry')
  assert.equal(s.requests.length,1)
  assert.equal(s.requests[0].req.url,endpoint)
  assert.equal(JSON.parse(s.parts[0].fileInfo.slice(tag.length)).fileType,'5')
  for(const opts of [{unlisted:true},{wrongSize:true}]){
    const bad=fixture(opts)
    await assert.rejects(bad.run(),/receipt|pending/)
    assert.equal(bad.session.submitted,true)
  }
})

test('Wopan refuses family, duplicates, short reads, cancellation, account changes and late conflicts',async()=>{
  assert.throws(()=>fixture({parent:'@family:1'}))
  for(const opts of [{exists:true},{changed:true},{cancel:true},{short:true}]){
    const s=fixture(opts)
    await assert.rejects(s.run())
    assert.equal(s.parts.length,0)
    assert.equal(s.session.submitted,false)
  }
  for(const opts of [{logout:true},{late:true}]){
    const s=fixture({...opts,size:part*2})
    await assert.rejects(s.run(),/account|duplicate|conflict/)
    assert.equal(s.parts.length,1)
    assert.equal(s.session.submitted,false)
  }
})

test('Wopan folder creation checks identity against the personal listing and rejects conflicting names',async()=>{
  const s=fixture()
  assert.equal((await s.session.directory('photos','')).id,'sub')
  await assert.rejects(fixture({wrongFolder:true}).session.directory('photos',''))
})

test('Wopan confirms the final storage fid against private metadata, never the public directory ID',async()=>{
  for(const data of [{fid:'different-storage-id'},{fid:'entry'},{fid:null},{fid:''},{fid:true},{fid:'malformed\n'}]){
    const s=fixture({response:{code:'0000',data}})
    await assert.rejects(s.run(),/receipt|reply/)
    assert.equal(s.parts.length,1)
    assert.equal(s.session.submitted,true)
  }
  for(const opts of [
    {directory:{fid:'another-id'}},{directory:{fid:undefined}},
    {response:{code:'0000',fid:'top',data:{fid:'storage-only'}}},
    {size:2*part,reply:f=>({code:'0000',data:{fid:f.partIndex===f.totalPart?'different-storage-id':'storage-only'}})}
  ]){
    const s=fixture(opts)
    await assert.rejects(s.run(),/receipt|reply/)
    assert.equal(s.session.submitted,true)
  }
  for(const opts of [
    {response:{code:'0000'}},
    {response:{code:'0000',fid:'storage-only'}},
    {raw:'{"code":"0000","data":{"fid":9007199254740993}}',directory:{fid:'9007199254740993'}}
  ]){
    const s=fixture(opts)
    assert.equal(await s.run(),'entry')
    const [publicRow]=await s.session.remote.reader.list('0')
    assert.ok(!JSON.stringify(publicRow).includes(opts.directory?.fid??'storage-only'))
  }
})

test('Wopan regional HEAD 405 allows the first POST and 5xx switches only before file bytes',async()=>{
  for(const head of [200,204,405,500,501,502,503,504]){
    const s=fixture({head})
    assert.equal(await s.run(),'entry')
    assert.deepEqual(s.requests.map(x=>x.req.method),['HEAD','POST'])
    assert.equal(s.requests[1].req.url,head>=500?endpoint:region+'/openapi/client/upload2C')
    assert.equal(s.requests[0].req.body,undefined)
    assert.deepEqual(Object.keys(s.requests[0].req.headers),['User-Agent'])
  }
})

test('Wopan HEAD authorization, redirects and rate limits never send a part or try a new zone',async()=>{
  for(const head of [301,307,401,403,404,429]){
    const s=fixture({head})
    await assert.rejects(s.run())
    assert.equal(s.requests.length,1,'status '+head)
    assert.equal(s.parts.length,0)
    assert.equal(s.reads.length,0)
    assert.equal(s.session.submitted,false)
  }
  for(const post of [405,429,501,503]){
    const s=fixture({post})
    await assert.rejects(s.run())
    assert.deepEqual(s.requests.map(x=>x.req.method),['HEAD','POST'])
    assert.equal(s.session.submitted,true)
  }
})
