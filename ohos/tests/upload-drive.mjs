// Local-only Drive v1 and Guangya uploads through real adapters and queue.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash,createHmac} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const platforms=['xunlei','pikpak','guangya']
const secret='synthetic-ephemeral-secret'
const token='temporary-object-token'
const key='temporary-access'
const bucket='fixture-bucket'
const path='volume/test'
const md5=bytes=>createHash('md5').update(bytes).digest('hex')
const sha256=bytes=>createHash('sha256').update(bytes).digest('hex')
const sign=(algo,key,bytes)=>createHmac(algo,key).update(bytes).digest()
const hash={createHash:name=>{
  const value=createHash(name)
  return {update:chunk=>value.update(Buffer.from(chunk)),digest:()=>value.digest('hex')}
}}
const cryptoFramework={
  createSymKeyGenerator:algo=>({async convertKey({data}){assert.equal(algo,'HMAC');return Buffer.from(data)}}),
  createMac:name=>{
    let mac
    return {async init(key){mac=createHmac(name.toLowerCase(),key)},async update({data}){mac.update(data)},
      async doFinal(){return {data:new Uint8Array(mac.digest())}}}
  }
}

function digest(bytes) {
  const hashes=createHash('sha1')
  for(let i=0;i<bytes.length;i+=262144)hashes.update(createHash('sha1').update(bytes.subarray(i,i+262144)).digest())
  return hashes.digest('hex').toUpperCase()
}

function fixture(platform,opts={}) {
  const api={xunlei:'api-pan.xunlei.com',pikpak:'api-drive.mypikpak.com',guangya:'api.guangyapan.com'}[platform]
  const x=platform==='xunlei'
  const g=platform==='guangya'
  const endpoint=x?'upload.xunlei.com':g?'oss-cn-shanghai.aliyuncs.com':'upload.mypikpak.com'
  const host=platform==='pikpak'?endpoint:bucket+'.'+endpoint
  const bytes=Buffer.alloc(opts.size||7,42)
  bytes[bytes.length-1]=13
  const sum=g?md5(bytes):digest(bytes)
  const login={cookie:false,platform,access:'private-account-credential',verification:'challenge-credential',device:'owner-device',
    subject:'owner',client:'web'}
  const s={active:true,calls:[],begins:0,parts:[],merges:0,polls:0,rows:[],storage:[],fsClose:0}
  const stat={isFile:()=>true,isSymbolicLink:()=>false,ino:42n,size:bytes.length,mtime:100,mtimeNs:10n,ctimeNs:1n,location:1}
  const fs={stat:async()=>({...stat}),close:async()=>{s.fsClose++},read:async (fd,out,{offset,length})=>{
    new Uint8Array(out).set(bytes.subarray(offset,offset+length))
    return length
  }}
  const folder={id:'dir',fileId:'dir',parent_id:'',parentId:'',name:'photos',kind:'drive#folder',resType:2,phase:'PHASE_TYPE_COMPLETE'}
  const row=g?{fileId:'saved',fileName:'report.txt',fileSize:bytes.length,parentId:'',resType:1,md5:sum}:
    {id:'saved',kind:'drive#file',phase:'PHASE_TYPE_COMPLETE',name:'report.txt',parent_id:'',hash:sum,size:String(bytes.length)}
  if(opts.exists)s.rows.push(row)
  const creds={endpoint:opts.endpoint||endpoint,bucket,key:opts.path||path,access_key_id:key,
    access_key_secret:secret,security_token:opts.missing?'':opts.leak?login.access:token}
  function add() {
    if(!s.rows.some(f=>f.id==='saved'||f.fileId==='saved'))s.rows.push(opts.wrongList?{...row,id:'wrong',fileId:'wrong'}:row)
  }
  function control(req) {
    const {url,method,headers}=req
    assert.equal(url.hostname,api)
    assert.equal(headers.Authorization,'Bearer '+login.access)
    assert.equal(headers.Cookie,undefined)
    if(!g)assert.equal(headers['X-Captcha-Token'],login.verification)
    const body=req.body?JSON.parse(req.body):{}
    const route=url.pathname
    if(g) {
      assert.equal(headers.did,login.device)
      if(route==='/userres/v1/file/get_file_list')return {code:0,data:{list:s.rows}}
      if(route==='/userres/v1/file/create_dir'){
        assert.equal(body.failIfNameExist,true)
        s.rows.push(folder)
        return {code:0,data:folder}
      }
      if(route==='/nd.bizuserres.s/v1/get_res_center_token'){
        s.begins++
        assert.deepEqual(body,{capacity:2,name:'report.txt',parentId:'',res:{fileSize:bytes.length,md5:sum}})
        if(opts.challenge)return {code:401,success:false}
        const task={taskId:'issued',bucketName:bucket,objectPath:creds.key,fullEndPoint:creds.endpoint,
          creds:{accessKeyID:key,secretAccessKey:secret,sessionToken:creds.security_token}}
        if(opts.rapid)add()
        if(opts.mismatched)task.parentId='other'
        if(opts.canceled)task.status='canceled'
        if(opts.mixedKeys){
          task.accessKeyID=task.creds.accessKeyID
          delete task.creds.accessKeyID
        }
        return {code:opts.rapid?156:0,data:task}
      }
      assert.equal(route,'/nd.bizuserres.s/v1/file/get_info_by_task_id')
      assert.equal(body.taskId,'issued')
      s.polls++
      if(opts.pending&&s.polls===1)return {code:145,data:{taskId:'issued',fileId:'premature'}}
      return {code:0,data:{fileId:'saved',taskId:opts.badReceipt?'foreign':'issued'}}
    }
    if(route==='/drive/v1/files'&&method==='GET'){
      assert.equal(url.searchParams.get('parent_id'),'')
      return {files:s.rows}
    }
    if(route==='/drive/v1/files/saved'&&method==='GET'){
      s.polls++
      if(opts.pending&&s.polls===1)return {...row,phase:'PHASE_TYPE_RUNNING'}
      return {...row,id:opts.badReceipt?'foreign':'saved'}
    }
    assert.equal(route,'/drive/v1/files')
    assert.equal(method,'POST')
    assert.equal(body.parent_id,'')
    if(body.kind==='drive#folder') {
      s.rows.push(folder)
      return {file:folder}
    }
    s.begins++
    assert.equal(body.hash,sum)
    assert.equal(body.size,x?bytes.length:String(bytes.length))
    assert.equal(body.upload_type,'UPLOAD_TYPE_RESUMABLE')
    if(opts.challenge)return {error:'captcha_required',error_code:9}
    if(opts.canceled)return {file:row,task:{phase:'PHASE_TYPE_CANCELED'}}
    if(opts.mismatched)return {file:{...row,parent_id:'other'},resumable:{params:creds}}
    if(opts.rapid){add();return {file:row}}
    if(opts.shadow)s.rows.push({...row,name:'other.txt'})
    return {file:{...row,phase:'PHASE_TYPE_RUNNING'},upload_type:'UPLOAD_TYPE_RESUMABLE',resumable:{params:creds}}
  }

  function verify(req) {
    const {url,headers:h,method}=req
    assert.equal(url.hostname,host)
    assert.equal(url.protocol,'https:')
    assert.equal(url.pathname,'/'+path)
    for(const name of ['Cookie','X-Captcha-Token','X-Client-Id','X-Device-Id'])assert.equal(h[name],undefined)
    for(const sensitive of [secret,login.access,login.verification])assert.ok(!JSON.stringify(h).includes(sensitive))
    if(x) {
      const timestamp=h['x-amz-date']
      const date=timestamp.slice(0,8)
      const scope=date+'/xunlei/s3/aws4_request'
      const names='host;x-amz-content-sha256;x-amz-date;x-amz-security-token'
      const digest=sha256(req.body instanceof ArrayBuffer?Buffer.from(req.body):req.body||'')
      assert.equal(h['x-amz-content-sha256'],digest)
      assert.equal(h['x-amz-security-token'],token)
      const fields='host:'+host+'\nx-amz-content-sha256:'+digest+'\nx-amz-date:'+timestamp+'\nx-amz-security-token:'+token+'\n'
      const canonical=[method,url.pathname,url.search.slice(1),fields,names,digest].join('\n')
      let k='AWS4'+secret
      for(const value of [date,'xunlei','s3','aws4_request'])k=sign('sha256',k,value)
      const signature=sign('sha256',k,['AWS4-HMAC-SHA256',timestamp,scope,sha256(canonical)].join('\n')).toString('hex')
      assert.equal(h.Authorization,'AWS4-HMAC-SHA256 Credential='+key+'/'+scope+', SignedHeaders='+names+', Signature='+signature)
    } else {
      assert.equal(h['x-oss-security-token'],token)
      const query=url.searchParams.has('uploads')?'?uploads':url.search
      const canonical=[method,'',h['Content-Type'],h.Date,'x-oss-security-token:'+token,'/'+bucket+'/'+path+query].join('\n')
      assert.equal(h.Authorization,'OSS '+key+':'+sign('sha1',secret,canonical).toString('base64'))
    }
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body})}},
    createSession:({requestConfiguration:cfg})=>({
      async fetch(req) {
        assert.equal(cfg.transfer.autoRedirect,false)
        const {url,method}=req
        s.calls.push([method,url.hostname,url.pathname])
        if(!req.destination){
          const data=control(req)
          return {statusCode:200,toString:()=>JSON.stringify(data)}
        }
        s.storage.push([method,url.hostname])
        verify(req)
        const answer=(raw,tag='')=>{
          if(raw)req.destination(new TextEncoder().encode(raw).buffer)
          return {statusCode:opts.redirect?307:200,headers:tag?{ETag:'"'+tag+'"'}:{}}
        }
        if(url.searchParams.has('uploads')) {
          assert.equal(method,'POST')
          return answer('<InitiateMultipartUploadResult><Bucket>'+bucket+'</Bucket><Key>'+path+
            '</Key><UploadId>part-job</UploadId></InitiateMultipartUploadResult>')
        }
        if(method==='PUT'){
          const payload=Buffer.from(req.body)
          if (opts.cut && !s.cut) {
            s.cut=true
            s.rows.push({...row,phase:'PHASE_TYPE_RUNNING'})
            throw new Error('interrupted')
          }
          s.parts.push(payload)
          if(opts.switch)s.active=false
          if(opts.late)s.rows.push({...row,id:'late',fileId:'late'})
          if(!url.searchParams.has('partNumber'))add()
          else {
            assert.equal(url.searchParams.get('uploadId'),'part-job')
            assert.equal(url.searchParams.get('partNumber'),String(s.parts.length))
          }
          return answer(opts.failed?'<Error><Code>Denied</Code></Error>':'',opts.badTag?'0'.repeat(32):md5(payload))
        }
        assert.equal(method,'POST')
        assert.equal(url.searchParams.get('uploadId'),'part-job')
        assert.ok(Buffer.concat(s.parts).equals(bytes))
        assert.ok(req.body.includes(md5(s.parts[0])))
        s.merges++
        add()
        if(opts.lost)throw new Error('lost response')
        return answer('<CompleteMultipartUploadResult><Key>'+path+'</Key><Bucket>'+bucket+'</Bucket></CompleteMultipartUploadResult>')
      },
      close(){},cancel(){}
    })
  }
  const AccountStore={active:()=>s.active?login:undefined,valid:key=>s.active&&key===login,confirm:async key=>s.active&&key===login,
    ownerId:()=>'fixture-owner',watching:()=>()=>s.active}
  const apiCode=loadDrive(['drives/Transport.ets','drives/DriveV1.ts','drives/Guangya.ts',
    ...['UploadFile','ObjectUpload','DriveUpload','UploadSession','PersonalUpload','UploadSelection','UploadTask','UploadQueue']
      .map(v=>'uploads/'+v+'.ets')],['UploadSession','UploadQueue'],
    {rcp,hash,fs,cryptoFramework,AccountStore,UploadRow:undefined,extension:()=>'.txt',mimeOf:()=>'text/plain',deviceInfo:{sdkApiVersion:26},
      setInterval:()=>1,clearInterval:()=>{}})
  const q=apiCode.UploadQueue
  s.queue=q
  s.folder=()=>new apiCode.UploadSession(platform,'0',login.access,()=>true).directory('photos','')
  s.run=async()=>{
    const source={name:'report.txt',bytes:bytes.length,valid:()=>true,prepare:async()=>({fd:1,name:'original'}),
      cancel(){},dispose:async()=>{}}
    await q.copy({getApplicationContext:()=>({on(){},off(){}})},platform,'0',[source])
    for(let i=0;i<40&&q.rows()[0].active;i++)await new Promise(resolve=>setImmediate(resolve))
    const [result]=q.rows()
    assert.equal(result.active,false)
    return result
  }
  return s
}

for(const platform of platforms) {
  test(platform+' verifies scoped object uploads, asynchronous receipts and matching final file IDs',async()=>{
    const s=fixture(platform,{size:8*1024*1024+13,pending:true})
    const row=await s.run()
    assert.equal(row.finished,true,row.error)
    assert.equal(s.begins,1)
    assert.deepEqual(s.parts.map(p=>p.length),[8*1024*1024,13])
    assert.equal(s.merges,1)
    assert.equal(s.polls,2)
    assert.equal(s.fsClose,1)
    assert.equal((await fixture(platform).folder()).id,'dir')
  })

  test(platform+' accepts instant completion only with a matching receipt and fresh directory',async()=>{
    const s=fixture(platform,{rapid:true})
    assert.ok((await s.run()).finished)
    assert.equal(s.storage.length,0)
    for(const options of [{badReceipt:true},{wrongList:true}]){
      const invalid=fixture(platform,{rapid:true,...options})
      const row=await invalid.run()
      assert.ok(!row.finished&&row.uncertain&&!row.retryable)
      assert.equal(invalid.storage.length,0)
    }
  })

  test(platform+' rejects conflicts, verification gates and foreign or unrestricted storage grants',async()=>{
    const exists=fixture(platform,{exists:true})
    assert.match((await exists.run()).error,/同名/)
    assert.equal(exists.begins,0)
    for(const options of [{challenge:true},{mismatched:true},{canceled:true},{endpoint:'https://storage.foreign.invalid'},
      {path:'../new'},{path:'a/%2e%2e/b'},{missing:true},{leak:true}]){
      const refused=fixture(platform,options)
      const row=await refused.run()
      assert.equal(row.finished,false)
      assert.equal(refused.storage.length,0)
      assert.equal(refused.begins,1)
      assert.ok(!JSON.stringify(row).includes('credential'))
    }
  })

  test(platform+' never accepts redirects, bad storage receipts, changed accounts or a lost commit',async()=>{
    for(const options of [{redirect:true},{switch:true},{failed:true},{badTag:true},{lost:true},{late:true}]){
      const s=fixture(platform,{...options,size:platform==='xunlei'&& (options.lost||options.late)?8*1024*1024+1:99})
      const row=await s.run()
      assert.equal(row.finished,false)
      assert.equal(s.merges,options.lost?1:0)
      if(options.lost)assert.ok(row.uncertain&&!row.retryable)
    }
  })
}

test('Xunlei small upload sends one signed PUT and follows up with the authoritative status',async()=>{
  const s=fixture('xunlei')
  const row=await s.run()
  assert.ok(row.finished,row.error)
  assert.deepEqual(s.storage,[['PUT','fixture-bucket.upload.xunlei.com']])
  assert.equal(s.polls,1)
})

test('Guangya accepts explicitly split temporary fields and waits for terminal status',async()=>{
  const s=fixture('guangya',{mixedKeys:true,pending:true})
  const row=await s.run()
  assert.ok(row.finished,row.error)
  assert.equal(s.polls,2)
})

test('a reserved drive item that changes name before upload cannot be committed',async()=>{
  for(const platform of ['xunlei','pikpak']) {
    const s=fixture(platform,{shadow:true})
    const row=await s.run()
    assert.ok(!row.finished)
    assert.equal(s.merges,0)
    assert.equal(s.polls,0)
  }
})

test('object sender only accepts the provider-specific storage routes and methods',()=>{
  const {uploadObjectRoute:allowed}=loadDrive(['uploads/UploadSession.ets'],['uploadObjectRoute'])
  const wo='https://tjupload.pan.wo.cn/openapi/client/upload2C'
  assert.equal(allowed('wopan','HEAD',wo),true)
  assert.equal(allowed('wopan','POST',wo),true)
  for(const route of [
    ['wopan','GET',wo],['wopan','POST',wo+'?next=bad'],
    ['xunlei','POST','https://api-pan.xunlei.com/drive/v1/files'],
    ['xunlei','POST','https://upload.xunlei.com/part'],
    ['xunlei','PUT','https://upload.xunlei.com/part?uploads='],
    ['xunlei','POST','https://upload.xunlei.com/part?partNumber=1&uploadId=one'],
    ['xunlei','PUT','https://upload.xunlei.com/part?partNumber=1&uploadId=bad%3F'],
    ['guangya','PUT','https://foo.oss-cn-beijing.aliyuncs.com/part'],
    ['pikpak','PUT','https://upload.mypikpak.com/part'],
    ['pikpak','POST','https://api-drive.mypikpak.com/drive/v1/files'],
    ['guangya','POST','https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_center_token'],
    ['xunlei','PUT','https://upload.xunlei.com/uploads/../other'],
    ['xunlei','PUT','https://a.b.xunlei.com/key?accessToken=credential'],
    ['ilanzou','POST','https://upload.qiniup.com/buckets/wpanstore-lanzou/objects/a/uploads/..'],
    ['ilanzou','POST','https://upload.qiniup.com.evil.invalid/'],
    ['feijipan','PUT','https://1500033322.vodpro-upload.com/not/the/registered/bucket'],
    ['unknown','PUT','https://upload.xunlei.com/key']]) assert.equal(allowed(...route),false)
})

test('custom 10 MiB slices and Baidu checksums share a single pass with a bounded part count',async()=>{
  const part=10*1024*1024
  const bytes=Buffer.alloc(part+17,131)
  bytes[bytes.length-1]=51
  const stat={isFile:()=>true,ino:9n,size:bytes.length,mtime:1,mtimeNs:2n,ctimeNs:3n,location:1}
  let read=0
  const fs={stat:async()=>stat,read:async(fd,out,{offset,length})=>{
    new Uint8Array(out).set(bytes.subarray(offset,offset+length))
    read+=length
    return length
  }}
  const changes=[]
  const {UploadFile,BAIDU_BLOCK}=loadDrive(['uploads/UploadFile.ets'],['UploadFile','BAIDU_BLOCK'],
    {hash,fs,mimeOf:()=>'',extension:()=>''})
  const file=new UploadFile({fd:1,name:'document'},stat,()=>{},info=>changes.push(info))
  file.checking(23)
  assert.equal(changes[0].done,23)
  const content=await file.hashes(false,true,part)
  assert.equal(read,bytes.length)
  assert.deepEqual(content,{md5:md5(bytes),sha1:'',slice:'',blocks:[md5(bytes.subarray(0,part)),md5(bytes.subarray(part))]})
  const baidu=await file.hashes(true,true,part)
  assert.equal(baidu.slice,md5(bytes.subarray(0,256*1024)))
  assert.equal(baidu.blocks.length,3)
  for(let i=0;i<3;i++)assert.equal(baidu.blocks[i],md5(bytes.subarray(i*BAIDU_BLOCK,(i+1)*BAIDU_BLOCK)))
  assert.deepEqual((await file.hashes(false,true)).blocks,[])
  for(const invalid of [NaN,-1,1,1.5,part-1])await assert.rejects(file.hashes(false,true,invalid),/range/)
  const huge=new UploadFile({fd:1,name:'too-many-parts'},{...stat,size:part*10000+1},()=>{},()=>{})
  await assert.rejects(huge.hashes(false,true,part),/large/)
  assert.equal(read,bytes.length*3)
})

test('Record storage limits method, path and operation to the specific pending object',()=>{
  const {uploadObjectRoute:allowed}=loadDrive(['uploads/UploadSession.ets'],['uploadObjectRoute'])
  const qiniu='https://upload.qiniup.com/buckets/wpanstore-lanzou/objects/eA==/uploads'
  const vod='https://1500033322.vodpro-upload.com/9b5hmmeuqkg00qf/storage/files/2026/12/31/u/user/1234567890123'+'a'.repeat(32)+'.gz'
  for(const [platform,method,url] of [
    ['ilanzou','POST','https://upload.qiniup.com/'],['ilanzou','POST',qiniu],
    ['ilanzou','POST',qiniu+'/abc='],['ilanzou','PUT',qiniu+'/abc=/1'],
    ['feijipan','PUT',vod],['feijipan','POST',vod+'?uploads='],['feijipan','POST',vod+'?uploadId=abc%3D'],
    ['feijipan','PUT',vod+'?partNumber=2&uploadId=abc%3D']
  ]) {
    assert.equal(allowed(platform,method,url),true,url)
    assert.equal(allowed(platform,method==='PUT'?'POST':'PUT',url),false)
    assert.equal(allowed(platform,'DELETE',url),false)
    assert.equal(allowed(platform,method,url+'&other=1'),false)
    assert.equal(allowed(platform==='ilanzou'?'feijipan':'ilanzou',method,url),false)
  }
})

test('directory IDs are scoped to the correct personal drive and reject family space handles',()=>{
  const {uploadSupported,validParent}=loadDrive(['uploads/UploadFile.ets'],['uploadSupported','validParent'])
  for(const [platform,id] of [['ilanzou','d:8'],['feijipan','d:7'],['tianyi','345']]){
    assert.ok(uploadSupported(platform))
    assert.ok(validParent(platform,'0')&&validParent(platform,id))
    for(const bad of ['','@spaces','family:1:2','f:7','-11','d:0','d:07','undefined','root'])assert.ok(!validParent(platform,bad))
  }
  assert.ok(!validParent('ilanzou','8')&&!validParent('tianyi','d:8'))
  assert.ok(!uploadSupported('unknown'))
})

test('all newly registered upload adapters are bound to the active account and login method',async()=>{
  let login,requests=0
  const AccountStore={active:()=>login,valid:current=>current===login}
  const handlers={DriveUpload:['xunlei','guangya','pikpak'],WopanUpload:['wopan'],
    RecordUpload:['ilanzou','feijipan'],TianyiUpload:['tianyi'],WeiyunUpload:['weiyun']}
  const env={AccountStore,rcp:{createSession(){requests++;throw new Error('unexpected transport')}}}
  for(const [adapter,registered] of Object.entries(handlers))env[adapter]=class {
    constructor(current,parent,send){
      assert.equal(parent,'0')
      assert.equal(current,login)
      assert.ok(registered.includes(current.platform))
      this.reader={close(){}}
      this.send=send
    }
  }
  const {UploadSession,uploadAccess,validParent,uploadObjectRoute:allowed}=loadDrive(
    ['uploads/UploadFile.ets','uploads/UploadSession.ets'],['UploadSession','uploadAccess','validParent','uploadObjectRoute'],env)
  const address='https://upload.weiyun.com/ftnup_v2/weiyun?g_tk=session-csrf&cmd=247121'
  assert.ok(allowed('weiyun','POST',address))
  assert.ok(!allowed('weiyun','GET',address))
  for(const other of [address+'&next=abc',address.replace('upload.','www.'),address.replace('121','120'),
    address.replace('session-csrf',''),address.replace('session-csrf','wrong&other=field')]) {
    assert.ok(!allowed('weiyun','POST',other))
  }
  for(const platform of Object.values(handlers).flat()){
    const cookie=['weiyun','tianyi'].includes(platform)
    const access=cookie?'token=private; user=one':'first-personal-access'
    assert.equal(validParent(platform,'@spaces'),false)
    assert.equal(validParent(platform,'family:1:0'),false)
    login={platform,cookie:!cookie,access:cookie?'own-bearer':access}
    await assert.rejects(uploadAccess(platform),/login/)
    login={platform,cookie,access}
    assert.equal(await uploadAccess(platform),access)
    const session=new UploadSession(platform,'0',access,()=>true)
    if(platform==='weiyun'){
      for(const headers of [{Cookie:'abc'},{host:'elsewhere'},{Authorization:'Bearer another'},
          {'Proxy-Authorization':'wrong'},{'X-Captcha-Token':'bad'},{'Cookie ':'bad'},{'X-Other':access}]) {
        await assert.rejects(session.remote.send('POST',address,headers),/host/)
      }
    }
    login={platform,cookie,access:'second-personal-access'}
    await assert.rejects(session.remote.send('POST',address,{}),/account/)
    assert.throws(()=>new UploadSession(platform,'0',access,()=>true),/account/)
    session.close()
  }
  assert.equal(requests,0)
})

test('Drive v1 hashes binary pieces with upstream GCID boundaries',async()=>{
  // Independent known vector from test/remaining_upload_protocol_test.dart.
  const bytes=Buffer.alloc(262144+17)
  for(let i=0;i<bytes.length;i++)bytes[i]=(i*7)%256
  const stat={isFile:()=>true,ino:9n,size:bytes.length,mtime:1,mtimeNs:2n,ctimeNs:3n,location:1}
  let proposed=0
  const fs={stat:async()=>stat,read:async(fd,out,{offset,length})=>{
    if(fd===2){proposed=length;throw new Error('first-block-observed')}
    new Uint8Array(out).set(bytes.subarray(offset,offset+length))
    return length
  }}
  const {UploadFile}=loadDrive(['uploads/UploadFile.ets'],['UploadFile'],{fs,hash,mimeOf:()=>'',extension:()=>''})
  const file=new UploadFile({fd:1,name:'vector'},stat,()=>{},()=>{})
  for(const platform of ['xunlei','pikpak'])assert.equal(await file.gcid(platform),'B0B2EE87BE21864B5248596E8F69F89191D8706F')
  const MiB=1024*1024
  for(const [size,thunder,pikpak] of [
    [128*MiB-1,256,256],[128*MiB,256,512],[128*MiB+1,512,512],
    [256*MiB,512,2048],[256*MiB+1,1024,1024],[512*MiB,1024,1024],[512*MiB+1,2048,2048]
  ]){
    const source=new UploadFile({fd:2,name:'boundary'},{...stat,size},()=>{},()=>{})
    for(const [platform,kib] of [['xunlei',thunder],['pikpak',pikpak]]) {
      await assert.rejects(source.gcid(platform),/first-block-observed/)
      assert.equal(proposed,kib*1024,platform+' '+size)
    }
  }
})

test('retry of a reserved Drive v1 node checks for the unfinished item before sending data again',async()=>{
  for(const platform of ['xunlei','pikpak']) {
    const s=fixture(platform,{size:8*1024*1024+13,cut:true})
    const first=await s.run()
    assert.ok(first.retryable&&!first.finished&&!first.uncertain)
    const retry=async()=>{
      s.queue.start(first.id)
      for(let i=0;i<45&&s.queue.rows()[0].active;i++)await new Promise(resolve=>setImmediate(resolve))
      return s.queue.rows()[0]
    }
    const blocked=await retry()
    assert.match(blocked.error,/上次上传/)
    assert.ok(blocked.retryable&&!blocked.uncertain&&!blocked.finished)
    assert.equal(s.begins,1)
    assert.equal(s.fsClose,1)
    s.rows.length=0
    const done=await retry()
    assert.ok(done.finished,done.error)
    assert.equal(s.begins,2)
    assert.equal(s.merges,1)
  }
})
