// End-to-end, in-memory picker, token accounts, real adapters and queue.
// No real file handles, credentials, storage, network, account or device.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {createHash} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const selected='file://docs/data/docs/'
const access='synthetic-private-credential'
const md5=bytes=>createHash('md5').update(bytes).digest('hex')
const objectUrl=(ali,index)=>'https://'+(ali?'drive.oss-cn-hangzhou.aliyuncs.com':'upload.123pan.cn')+
  '/volume/object?uploadId=job&partNumber='+index+'&Signature=signed'
const stateFor=(platform='aliyun',opts={})=>{
  const ali=platform==='aliyun'
  const account={platform,cookie:false,subject:'user',device:'device',access,client:'web'}
  const s={active:true,bytes:Buffer.alloc(opts.size||13,3),exports:[],requests:[],folders:[],commits:0,queries:0,
    writes:0,dir:opts.parent??(ali?'11:root':'0'),remote:new Map(),open:new Map(),serial:70,root:ali?'root':'0'}
  const store={
    active:()=>s.active?account:undefined,
    valid:v=>s.active && v===account,
    confirm:async v=>s.active && v===account,
    watching:()=>()=>s.active
  }
  const path=opts.folder?'desk/sub/report.txt':'report.txt'
  const tree=opts.folder?['desk','desk/sub','desk/empty',path]:[path]
  const table=new Map(tree.map((relative,i)=>['/data/docs/'+relative,{isDirectory:()=>relative!==path,
    isFile:()=>relative===path,isSymbolicLink:()=>false,ino:BigInt(i+1),size:relative===path?s.bytes.length:0,
    location:1,mtime:100,mtimeNs:100n,ctimeNs:100n}]))
  const fs={
    OpenMode:{READ_ONLY:0,NOFOLLOW:1,NONBLOCK:2,DIR:4},
    open:async name=>{
      const p=name.replace(/^file:\/\/docs/,'')
      assert.ok(table.has(p))
      const file={name:p.split('/').at(-1),fd:++s.serial,path:p}
      s.open.set(file.fd,p)
      return file
    },
    close:async file=>{assert.equal(s.open.delete(file.fd),true)},
    stat:async fd=>({...table.get(s.open.get(fd))}),
    lstat:async p=>({...table.get(p)}),
    listFile:async p=>[...table.keys()].filter(k=>k.startsWith(p+'/')&&!k.slice(p.length+1).includes('/')).map(k=>k.slice(p.length+1)),
    read:async (fd,data,{offset,length})=>{
      assert.ok(s.open.has(fd))
      new Uint8Array(data).set(s.bytes.subarray(offset,offset+length))
      return length
    }
  }
  const hash={createHash:name=>{
    const h=createHash(name)
    return {update:data=>h.update(Buffer.from(data)),digest:()=>h.digest('hex')}
  }}
  const picker={DocumentSelectMode:{FOLDER:1},DocumentSelectOptions:class {},DocumentViewPicker:class {
    async select(){s.onPick?.();return [selected+tree[0]]}
  }}
  const lists=parent=>s.remote.get(parent)||[]
  function add(parent,id,name,folder=false) {
    const size=folder?0:s.bytes.length
    const row=ali?{drive_id:'11',file_id:id,name,type:folder?'folder':'file',size,parent_file_id:parent}:
      {FileId:id,Type:folder?1:0,FileName:name,Size:size,ParentFileId:parent}
    s.remote.set(parent,[...lists(parent),row])
    return row
  }
  s.add=add
  const ok=data=>({code:0,data})
  function api(url,body) {
    const route=url.pathname
    if(route==='/v2/user/get')return {user_id:'user',resource_drive_id:'11',backup_drive_id:opts.single?'11':'22'}
    if(route==='/users/v1/users/device/create_session')return {result:true}
    if(route==='/adrive/v1/user/albums_info')return {data:{driveId:'99',canWrite:false}}
    if(route==='/adrive/v3/file/list')return {items:lists(body.parent_file_id)}
    if(route==='/b/api/file/list/new')return ok({InfoList:lists(url.searchParams.get('parentFileId')),Next:-1})
    if(route==='/adrive/v2/file/createWithFolders'||route==='/b/api/file/upload_request'){
      s.writes++
      if(ali){assert.equal(body.drive_id,'11');assert.equal(body.check_name_mode,'refuse')}
      else assert.equal(body.duplicate,1)
      const parent=ali?body.parent_file_id:String(body.parentFileId)
      const name=ali?body.name:body.fileName
      const id=String(++s.serial)
      if(body.type==='folder'||body.type===1) {
        s.folders.push(name)
        const row=add(parent,id,name,true)
        if(opts.wrongFolder) ali?row.file_id='wrong':row.FileId='44'
        return ali?{file_id:id,type:'folder'}:ok({Info:{FileId:id,Type:1}})
      }
      assert.equal(body.size,s.bytes.length)
      s.file={parent,name,id}
      if(ali) {
        const parts=body.part_info_list.map(p=>({part_number:p.part_number,
          content_type:'text/plain',upload_url:s.url?.(p.part_number)??objectUrl(true,p.part_number)})).reverse()
        return {file_id:id,drive_id:body.drive_id,upload_id:'job',part_info_list:parts}
      }
      assert.equal(body.etag,md5(s.bytes))
      if(opts.reuse)return ok({Reuse:true,FileId:'1000',Info:{...add(parent,id,name),Etag:body.etag}})
      return ok({Reuse:false,FileId:id,StorageNode:'node',Bucket:'bucket',Key:'object',UploadId:'job',
        ...(opts.keys?{AccessKeyId:'unsupported',SecretAccessKey:'unsupported'}:{})})
    }
    if(route==='/b/api/file/s3_upload_object/auth'||route==='/b/api/file/s3_repare_upload_parts_batch'){
      assert.equal(body.uploadId,'job')
      assert.equal(body.partNumberEnd,body.partNumberStart+1)
      const part=body.partNumberStart
      return ok({presignedUrls:{[part]:s.url?.(part)??objectUrl(false,part)}})
    }
    if(route==='/v2/file/complete'||route==='/b/api/file/upload_complete/v2'){
      s.commits++
      const {parent,id,name}=s.file
      assert.equal(ali?body.file_id:body.fileId,id)
      assert.equal(ali?body.upload_id:body.uploadId,'job')
      assert.ok(Buffer.concat(s.exports).equals(s.bytes))
      const row=add(parent,id,name)
      if(opts.mismatch)ali?row.size++:row.Size++
      s.onCommit?.()
      if(opts.lostAfter)throw new Error('no receipt')
      if(ali)return {...row,status:'available'}
      s.receipt={...row,Etag:md5(s.bytes)}
      if(opts.lost)throw new Error('dropped response')
      return ok(opts.poll?{}:{file_info:s.receipt})
    }
    if(route==='/b/api/file/upload_complete/result'){
      s.queries++
      if(opts.lostAfter)throw new Error('result unavailable')
      assert.equal(url.searchParams.get('uploadId'),'job')
      assert.equal(url.searchParams.get('fileId'),s.file.id)
      return ok({file_info:s.receipt})
    }
    throw new Error('unexpected endpoint '+route)
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body})}},
    createSession:({requestConfiguration:config})=>({
      async fetch(req) {
        assert.equal(config.transfer.autoRedirect,false)
        const {url,method,headers}=req
        s.requests.push({url,method,headers})
        assert.equal(headers.Cookie,undefined)
        if(method==='PUT'){
          assert.ok(!JSON.stringify(headers).includes(access) && !url.href.includes(access))
          assert.deepEqual(Object.keys(headers),['Content-Type'])
          s.exports.push(Buffer.from(req.body))
          s.onPut?.()
          if(opts.disconnect)throw new Error('lost PUT')
          if(opts.storageReply)req.destination(new TextEncoder().encode(opts.storageReply).buffer)
          return {statusCode:opts.redirect?307:opts.status||200,headers:{ETag:opts.corrupt?'0'.repeat(32):md5(Buffer.from(req.body))}}
        }
        assert.equal(headers.authorization??headers.Authorization,'Bearer '+access)
        assert.equal(url.origin,ali?(url.pathname==='/v2/user/get'?'https://user.aliyundrive.com':'https://api.aliyundrive.com'):'https://yun.123pan.cn')
        const payload=api(url,req.body?JSON.parse(req.body):{})
        if(opts.failure && url.pathname.endsWith(ali?'/complete':'/upload_complete/v2'))payload.success=false
        return {statusCode:200,toString:()=>JSON.stringify(payload)}
      },cancel(){},close(){}
    })
  }
  const {UploadQueue:q,verifyUploadURL,sendFile,validParent}=loadDrive([
    'drives/Transport.ets','drives/Aliyun.ets','drives/Pan123.ets',
    ...['UploadGrant','UploadFile','UploadSession','TokenUpload','PersonalUpload','UploadSelection','UploadTask','UploadQueue'].map(v=>'uploads/'+v+'.ets')
  ],['UploadQueue','verifyUploadURL','sendFile','validParent'],{
    AccountStore:store,rcp,fs,hash,picker,UploadRow:undefined,
    canIUse:()=>true,deviceInfo:{sdkApiVersion:26},setInterval:()=>1,clearInterval:()=>{},
    extension:()=>'.txt',mimeOf:()=>'text/plain',signDevice:async()=>({publicKey:'fixture',signature:'fixture'}),
    fileUri:{FileUri:class {isRemoteUri(){return false}}}
  })
  const context={getApplicationContext:()=>({on(){},off(){}})}
  s.q=q
  s.verify=verifyUploadURL
  s.send=sendFile
  s.valid=validParent
  s.pick=()=>q.pick(context,platform,s.dir,!!opts.folder)
  s.run=async()=>{
    assert.equal(await s.pick(),1)
    for(let i=0;i<40&&q.rows()[0].active;i++)await new Promise(resolve=>setImmediate(resolve))
    const row=q.rows()[0]
    assert.ok(!row.active)
    assert.equal(s.open.size,0)
    return row
  }
  return s
}

for(const platform of ['aliyun','pan123']){
  test(platform+' uploads a folder tree into the resolved account space, including empty directories',async()=>{
    const s=stateFor(platform,{folder:true})
    const row=await s.run()
    assert.ok(row.finished,row.error)
    assert.equal(row.files,1)
    assert.equal(row.completed,1)
    assert.deepEqual(s.folders,['desk','sub','empty'])
    assert.equal(s.commits,1)
    assert.equal(s.exports.length,1)
    assert.equal(s.remote.get(s.file.parent)[0][platform==='aliyun'?'name':'FileName'],'report.txt')
  })
}

for(const platform of ['aliyun','pan123']) {
  const ali=platform==='aliyun'
  test(platform+' sends complete, ordered, independently authorized parts with no bearer or cookie',async()=>{
    const chunk=(ali?10:16)*1024*1024
    const s=stateFor(platform,{size:chunk+3})
    s.bytes.fill(7,chunk)
    const row=await s.run()
    assert.ok(row.finished,row.error)
    assert.equal(row.done,s.bytes.length)
    assert.deepEqual(s.exports.map(b=>b.length),[chunk,3])
    assert.equal(s.commits,1)
    const parts=s.requests.filter(r=>r.method==='PUT')
    assert.deepEqual(parts.map(r=>r.url.searchParams.get('partNumber')),['1','2'])
    assert.ok(!JSON.stringify(row).includes(access))
  })

  test(platform+' blocks stale accounts before queueing and stops active jobs before a merge',async()=>{
    const changed=stateFor(platform)
    changed.onPick=()=>changed.active=false
    await assert.rejects(changed.pick(),/登录状态已变更/)
    assert.equal(changed.writes,0)
    const active=stateFor(platform)
    active.onPut=()=>active.active=false
    const row=await active.run()
    assert.equal(row.finished,false)
    assert.equal(row.retryable,false)
    assert.equal(active.commits,0)
  })

  test(platform+' never overwrites an existing or late-arriving name and verifies directory identity',async()=>{
    const exists=stateFor(platform)
    exists.add(exists.root,'30','REPORT.TXT')
    assert.match((await exists.run()).error,/同名/)
    assert.equal(exists.writes,0)
    const late=stateFor(platform)
    late.onPut=()=>late.add(late.root,'33','report.txt')
    assert.match((await late.run()).error,/同名/)
    assert.equal(late.commits,0)
    const changed=stateFor(platform,{folder:true,wrongFolder:true})
    const row=await changed.run()
    assert.equal(row.uncertain,true)
    assert.equal(changed.writes,1)
    assert.equal(changed.exports.length,0)
  })

  test(platform+' rejects changed completion receipts and prevents resubmission even after removal',async()=>{
    const s=stateFor(platform,{mismatch:true})
    const row=await s.run()
    assert.ok(row.uncertain&&!row.retryable&&!row.finished)
    s.q.remove(row.id)
    await assert.rejects(s.pick(),/未确认/)
    assert.equal(s.commits,1)
    assert.equal(s.writes,1)
  })

  test(platform+' does not PUT to a foreign host, follow a redirect or merge corrupt parts',async()=>{
    const host=stateFor(platform)
    host.url=()=>objectUrl(ali,1).replace('/volume','.evil.invalid/volume')
    assert.equal((await host.run()).finished,false)
    assert.equal(host.exports.length,0)
    for(const opts of [{corrupt:true},{redirect:true},{disconnect:true},{status:202},{status:206},
      {storageReply:'{"message":"access denied"}'},{storageReply:'{"state":0}'},
      {storageReply:'<html>verify</html>'},{storageReply:'<ns:Error/>'},{storageReply:'{"code":503}'},
      {storageReply:'{"code":0,"data":{"success":false}}'},{storageReply:'{"status":200,"error":"Denied"}'}]) {
      const s=stateFor(platform,opts)
      assert.equal((await s.run()).finished,false)
      assert.equal(s.commits,0)
      assert.equal(s.exports.length,1)
    }
  })
}

for(const platform of ['aliyun','pan123']) {
  test(platform+' cancellation before merge remains resumable, loss after commit never replays the write',async()=>{
    const before=stateFor(platform)
    before.onPut=()=>before.q.pause(before.q.rows()[0].id)
    const paused=await before.run()
    assert.ok(!paused.finished && !paused.uncertain && paused.retryable)
    assert.equal(before.commits,0)
    for(const opts of [{lostAfter:true},{cancel:true},{failure:true}]) {
      const s=stateFor(platform,opts)
      if(opts.cancel)s.onCommit=()=>s.q.pause(s.q.rows()[0].id)
      const row=await s.run()
      assert.ok(row.uncertain&&!row.retryable&&!row.finished)
      s.q.remove(row.id)
      await assert.rejects(s.pick(),/未确认/)
      assert.equal(s.commits,1)
      assert.equal(s.writes,1)
    }
  })
}

test('Aliyun rejects virtual roots and read-only albums and resolves a single root before picking',async()=>{
  for(const parent of ['0','99:root','another:unlisted','@family:1:d:0','11:..']) {
    const s=stateFor('aliyun',{parent})
    await assert.rejects(s.pick())
    assert.equal(s.writes,0)
  }
  const single=stateFor('aliyun',{parent:'0',single:true})
  assert.equal((await single.run()).parent,'11:root')
  assert.equal(single.commits,1)
})

test('123 receives a verified deduplication receipt or polls the same task after an ambiguous merge',async()=>{
  const reuse=stateFor('pan123',{reuse:true})
  assert.ok((await reuse.run()).finished)
  assert.equal(reuse.exports.length,0)
  assert.equal(reuse.commits,0)
  for(const opts of [{lost:true},{poll:true}]) {
    const s=stateFor('pan123',opts)
    const row=await s.run()
    assert.ok(row.finished,row.error)
    assert.equal(s.commits,1)
    assert.equal(s.queries,1)
    assert.equal(s.writes,1)
  }
  const key=stateFor('pan123',{keys:true})
  const row=await key.run()
  assert.equal(row.finished,false)
  assert.equal(key.exports.length,0)
  assert.equal(key.commits,0)
})

test('unknown providers and unsafe folder identifiers never fall through to a cookie adapter',async()=>{
  const s=stateFor('unknown')
  assert.equal(s.q.supports('unknown'),false)
  await assert.rejects(s.pick())
  for(const id of ['@spaces','@family:1:d:0','9999999999999999999999','421/1','-1','01','']) {
    assert.equal(s.valid('pan123',id),false)
  }
  const file={checking(){}}
  await assert.rejects(s.send({platform:'unknown',vacant:async()=>{}},file,access),/unsupported/)
  assert.equal(s.requests.length,0)
})

test('signed PUTs reject unsigned or foreign targets, embedded account data and substituted part numbers',()=>{
  const s=stateFor()
  const base=objectUrl(true,1)
  for(const wrong of [base.replace('https','http'),base.replace('drive.','drive:password@'),
    base.replace('/volume','/../volume'),base.replace('/volume','/%252e%252e/volume'),
    base.replace('/volume','/api/control'),base.replace('drive.oss-cn-hangzhou.aliyuncs.com','api.aliyundrive.com'),base.replace('/volume',':8443/volume'),base.split('&Signature')[0],
    base+'&Cookie=login',base+'&q='+access,base+'&partNumber=1',base.replace('partNumber=1','partNumber=2'),
    base.replace('uploadId=job','uploadId=other'),objectUrl(false,1)]) {
    assert.throws(()=>s.verify('aliyun',wrong,access,1,'job'))
  }
})

test('Quark, UC and Baidu reject conflicting business receipts and unexpected API routes',async()=>{
  const {baiduReply,UploadSession,QuarkUpload,checkStorageReply}=loadDrive([
    'AccountCookies.ets','uploads/UploadFile.ets','uploads/UploadSession.ets','uploads/BaiduUpload.ets','uploads/QuarkUpload.ets'
  ],['baiduReply','UploadSession','QuarkUpload','checkStorageReply'],{Personal:class{}})
  for(const platform of ['quark','uc','baidu']) {
    const cookie=platform==='baidu'?'BDUSS=fake-value':'__pus=fake-value; __puus=second-value'
    const session=new UploadSession(platform,'0',cookie,()=>true)
    await assert.rejects(session.send('POST',session.api+'other',{}), /host/)
    if(platform==='baidu') {
      assert.throws(()=>baiduReply('{"errno":0,"error_code":31061}'),/refused/)
      assert.throws(()=>new QuarkUpload(session),/unsupported/)
    } else {
      session.bindStorage('https://disk.oss-cn-test.aliyuncs.com')
      const object='https://disk.oss-cn-test.aliyuncs.com/file?partNumber=1&uploadId=job'
      await assert.rejects(session.send('PUT',object,{Authorization:'Bearer token'}),/host/)
      session.send=async()=>({raw:'{"status":200,"data":{"success":false,"task_id":"job"}}'})
      await assert.rejects(new QuarkUpload(session).upload({},{}),/refused/)
    }
  }
  checkStorageReply('<?xml version="1.0"?><CompleteMultipartUploadResult/>',true)
  assert.throws(()=>checkStorageReply('<CompleteMultipartUploadResult><s:Error/></CompleteMultipartUploadResult>',true))
})
