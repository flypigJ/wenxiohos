// End-to-end, in-memory picker, token accounts, real adapters and queue.
// No real file handles, credentials, storage, network, account or device.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {createHash} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const selected='file://docs/data/docs/'
const access='synthetic-private-credential'
const md5=bytes=>createHash('md5').update(bytes).digest('hex')
const objectUrl=(ali,index,job='job')=>'https://'+(ali?'drive.oss-cn-hangzhou.aliyuncs.com':'upload.123pan.cn')+
  '/volume/object?uploadId='+job+'&partNumber='+index+'&Signature=signed'
const stateFor=(platform='aliyun',opts={})=>{
  const ali=platform==='aliyun'
  const account={platform,cookie:false,subject:'user',device:'device',access,client:'web'}
  const s={active:true,bytes:Buffer.alloc(opts.size||13,3),exports:[],requests:[],folders:[],commits:0,queries:0,
    writes:0,dir:opts.parent??(ali?'11:root':'0'),remote:new Map(),open:new Map(),serial:70,root:ali?'root':'0'}
  const store={
    active:()=>s.active?account:undefined,
    valid:v=>s.active && v===account,
    confirm:async v=>s.active && v===account,
    ownerId:()=>'fixture-owner',watching:()=>()=>s.active
  }
  if(opts.bound){
    s.usable=true
    s.binding={platform,ownerId:'account-B',valid:()=>s.usable&&s.active}
    store.active=()=>{throw new Error('must not read the active account')}
    store.watchCopy=(binding,where)=>{
      assert.equal(binding,s.binding)
      assert.equal(platform,where)
      return s.binding.valid
    }
    store.copyLogin=(binding,where)=>{
      assert.equal(binding,s.binding)
      assert.equal(platform,where)
      if(!s.binding.valid())throw new Error('account')
      return account
    }
    store.verifyCopy=(binding,subject)=>{
      assert.equal(binding,s.binding)
      s.checked=(s.checked||0)+1
      return s.binding.valid()&&subject==='user'&&!s.mismatch
    }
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
  const jobs=new Map()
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
      const job='job'+id
      s.file={parent,name,id,parts:[]}
      jobs.set(job,s.file)
      if(ali) {
        const parts=body.part_info_list.map(p=>({part_number:p.part_number,
          content_type:'text/plain',upload_url:s.url?.(p.part_number)??objectUrl(true,p.part_number,job)})).reverse()
        return {file_id:id,drive_id:body.drive_id,upload_id:job,part_info_list:parts}
      }
      assert.equal(body.etag,md5(s.bytes))
      if(opts.rapid) {
        const row=add(parent,id,name)
        if(opts.rapid!=='missing')row.Etag=opts.rapid==='wrong'?'a'.repeat(32):body.etag
        if(opts.rapid==='switch')s.active=false
        if(opts.rapid==='ambiguous')return ok({FileId:id})
        return ok({Reuse:true,FileId:id,Info:{...row,Etag:body.etag}})
      }
      if(opts.reuse)return ok({Reuse:true,FileId:'1000',Info:{...add(parent,id,name),Etag:body.etag}})
      return ok({Reuse:false,FileId:id,StorageNode:'node',Bucket:'bucket',Key:'object',UploadId:job,
        ...(opts.keys?{AccessKeyId:'unsupported',SecretAccessKey:'unsupported'}:{})})
    }
    if(route==='/b/api/file/s3_upload_object/auth'||route==='/b/api/file/s3_repare_upload_parts_batch'){
      assert.ok(jobs.has(body.uploadId))
      assert.equal(body.partNumberEnd,body.partNumberStart+1)
      const part=body.partNumberStart
      return ok({presignedUrls:{[part]:s.url?.(part)??objectUrl(false,part,body.uploadId)}})
    }
    if(route==='/v2/file/complete'||route==='/b/api/file/upload_complete/v2'){
      s.commits++
      const file=jobs.get(ali?body.upload_id:body.uploadId)
      const {parent,id,name}=file
      assert.equal(ali?body.file_id:body.fileId,id)
      assert.ok(Buffer.concat(file.parts).equals(s.bytes))
      const row=add(parent,id,name)
      if(opts.mismatch)ali?row.size++:row.Size++
      s.onCommit?.()
      if(opts.lostAfter)throw new Error('no receipt')
      if(ali)return {...row,status:'available'}
      file.receipt={...row,Etag:md5(s.bytes)}
      if(opts.lost)throw new Error('dropped response')
      return ok(opts.poll?{}:{file_info:file.receipt})
    }
    if(route==='/b/api/file/upload_complete/result'){
      s.queries++
      if(opts.lostAfter)throw new Error('result unavailable')
      const file=jobs.get(url.searchParams.get('uploadId'))
      assert.equal(url.searchParams.get('fileId'),file.id)
      return ok({file_info:file.receipt})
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
          if(opts.temporary && s.exports.length===1)return {statusCode:opts.temporary,headers:{}}
          jobs.get(url.searchParams.get('uploadId')).parts[Number(url.searchParams.get('partNumber'))-1]=Buffer.from(req.body)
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
    canIUse:()=>true,deviceInfo:{sdkApiVersion:26},setInterval:tick=>{s.tick=tick;return 1},clearInterval:()=>{},
    extension:()=>'.txt',mimeOf:()=>'text/plain',signDevice:async()=>({publicKey:'fixture',signature:'fixture'}),
    fileUri:{FileUri:class {isRemoteUri(){return false}}}
  })
  const context={getApplicationContext:()=>({on:(_,fn)=>s.lifecycle=fn,off(){}})}
  s.copy=(...sources)=>q.copy(context,platform,s.dir,sources,'',s.binding)
  s.source=(name='shared.txt',properties={})=>{
    const copy={name,bytes:s.bytes.length,active:true,prepares:0,disposals:0,cancels:0,
      valid(){return this.active},
      async prepare(check,progress,reuse){
        this.prepares++
        check()
        assert.ok(!this.handle||!s.open.has(this.handle))
        if(this.known && reuse && await reuse(md5(s.bytes)))return
        progress(3)
        this.whileReading?.(progress)
        if(this.failure)throw new Error(this.failure)
        if(this.wait)await this.wait
        const fd=++s.serial
        const path='/sandbox/temporary-'+fd
        table.set(path,{...table.get('/data/docs/report.txt'),size:this.actual??s.bytes.length,
          isFile:()=>!this.invalidHandle,isDirectory:()=>!!this.invalidHandle})
        s.open.set(fd,path)
        this.handle=fd
        progress(s.bytes.length)
        return {fd,path,name:'random.cache'}
      },
      cancel(){this.cancels++;this.cancelRead?.()},
      async dispose(){
        this.disposals++
        if(this.handle)assert.ok(!s.open.has(this.handle))
        if(this.cleanup)await this.cleanup
        if(this.cleanupError)throw new Error('unexpected cache path')
      },
      ...properties}
    return copy
  }
  s.wait=async()=>{
    for(let i=0;i<100&&q.rows().some(row=>row.active);i++)await new Promise(resolve=>setImmediate(resolve))
    assert.ok(q.rows().every(row=>!row.active))
    assert.equal(s.open.size,0)
    return q.rows()
  }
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

test('Aliyun rejects a provisional listing after commit even at the expected ID, name and length',async()=>{
  const s=stateFor('aliyun')
  s.onCommit=()=>{s.remote.get(s.root)[0].status='uploading'}
  const row=await s.run()
  assert.ok(row.uncertain&&!row.finished&&!row.retryable)
  assert.equal(s.commits,1)
})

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

  test(platform+' transient response retries the same bytes and part without repeating initialization or completion',async()=>{
    const chunk=(ali?10:16)*1024*1024
    const s=stateFor(platform,{size:chunk+3,temporary:503})
    const row=await s.run()
    assert.ok(row.finished,row.error)
    assert.equal(s.writes,1)
    assert.equal(s.commits,1)
    const puts=s.requests.filter(r=>r.method==='PUT')
    const first=puts.filter(r=>r.url.searchParams.get('partNumber')==='1')
    assert.equal(first.length,2)
    assert.equal(first[0].url.href,first[1].url.href)
    assert.equal(puts.length,3)
    assert.deepEqual(s.exports[0],s.exports[puts.indexOf(first[1])])
    assert.equal(s.requests.filter(r=>r.url.pathname.endsWith('/s3_repare_upload_parts_batch')).length,ali?0:3)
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

test('cross-drive queue streams selected files one at a time with their original names, closing before cleanup',async()=>{
  const s=stateFor('aliyun')
  s.q.setConcurrency(1)
  const history=[]
  s.q.watch(rows=>history.push(...rows))
  let finishCleanup
  const a=s.source('first.txt',{cleanup:new Promise(resolve=>finishCleanup=resolve)})
  const b=s.source('second.txt')
  assert.equal(await s.copy(a,b),2)
  for(let i=0;i<30&&!a.disposals;i++)await new Promise(resolve=>setImmediate(resolve))
  assert.equal(a.disposals,1)
  assert.equal(b.prepares,0)
  assert.equal(s.open.size,0)
  assert.equal(s.q.rows().find(row=>row.name===a.name).active,true)
  finishCleanup()
  const rows=await s.wait()
  assert.ok(rows.every(row=>row.copying&&row.finished&&row.completed===1&&row.done===s.bytes.length),JSON.stringify(rows))
  assert.deepEqual(s.remote.get(s.root).map(entry=>entry.name),[a.name,b.name])
  assert.equal(b.disposals,1)
  assert.ok(history.some(row=>row.phase==='正在下载'&&row.done===3))
  assert.ok(history.some(row=>row.phase==='正在上传'))
  assert.ok(!JSON.stringify(history).includes('random.cache'))
  assert.equal(s.commits,2)
})

test('cross-drive batch validates sources, names, size and parent before reading any file',async()=>{
  const s=stateFor('pan123')
  assert.equal(await s.copy(),0)
  for(const opts of [{active:false},{name:'../evil'},{bytes:0},{bytes:NaN},{bytes:16*1024*1024*10000+1}]) {
    const source=s.source('a',opts)
    await assert.rejects(s.copy(s.source('b'),source))
    assert.equal(source.prepares,0)
  }
  await assert.rejects(s.copy(s.source('Share'),s.source('share')),/重复|同名/)
  assert.deepEqual(s.q.rows(),[])
  const family=stateFor('pan123',{parent:'@family:only'})
  await assert.rejects(family.copy(family.source()))
  assert.equal(s.writes,0)
  assert.equal(family.writes,0)
})

test('cross-drive detects remote collisions both before reading and immediately before upload',async()=>{
  for(const late of [false,true]) {
    const s=stateFor('pan123')
    const source=s.source('photo.jpg')
    const add=()=>s.add(s.root,'42','Photo.jpg')
    if(late)source.whileReading=add
    else add()
    await s.copy(source)
    const [row]=await s.wait()
    assert.match(row.error,/同名/)
    assert.equal(source.prepares,late?1:0)
    assert.equal(source.disposals,1)
    assert.equal(s.writes,0)
    assert.equal(row.uncertain,false)
  }
})

test('a revoked source, stale destination, directory or wrong size stops without a write and disposes the handle',async()=>{
  for(const reason of ['source','target','folder','truncated']) {
    const s=stateFor('pan123')
    const source=s.source('a')
    if(reason==='source')source.whileReading=()=>source.active=false
    if(reason==='target')source.whileReading=()=>s.active=false
    if(reason==='folder')source.invalidHandle=true
    if(reason==='truncated')source.actual=2
    await s.copy(source)
    const [row]=await s.wait()
    assert.ok(!row.uncertain&&!row.finished&&!row.retryable)
    assert.equal(source.disposals,1)
    assert.equal(s.writes,0)
  }
})

test('pausing a relay cancels reading, rejects new uploads of the same name and downloads afresh on resume',async()=>{
  const s=stateFor('pan123')
  const source=s.source('report.txt')
  let cancel
  source.wait=new Promise(resolve=>cancel=resolve)
  source.cancelRead=cancel
  await s.copy(source)
  for(let i=0;i<20&&!source.prepares;i++)await new Promise(resolve=>setImmediate(resolve))
  await assert.rejects(s.pick(),/重复/)
  const job=s.q.rows()[0].id
  s.q.pause(job)
  const [paused]=await s.wait()
  assert.ok(paused.retryable&&!paused.finished&&!paused.uncertain)
  assert.equal(source.cancels,1)
  assert.equal(source.disposals,1)
  assert.equal(s.writes,0)
  s.q.start(job)
  const [finished]=await s.wait()
  assert.equal(finished.finished,true)
  assert.equal(source.prepares,2)
  assert.equal(source.disposals,2)
  assert.equal(s.commits,1)
})

test('a lost cross-drive receipt never replays after removing the row or opening a normal picker',async()=>{
  const s=stateFor('aliyun',{lostAfter:true})
  const source=s.source('report.txt')
  await s.copy(source)
  const [row]=await s.wait()
  assert.ok(row.uncertain&&!row.retryable&&!row.finished)
  assert.equal(source.disposals,1)
  s.q.remove(row.id)
  await assert.rejects(s.copy(source),/未确认/)
  await assert.rejects(s.pick(),/未确认/)
  assert.equal(s.commits,1)
  assert.equal(source.prepares,1)
})

test('relay read errors stay distinct from an unknown commit, avoid leaking provider data and clean up',async()=>{
  for(const [failure,pattern,retryable] of [
    ['copy-space',/空间/,true],['copy-network',/读取|网络/,true],['copy-wifi',/Wi-Fi/,true],
    ['rate-limit',/过于频繁/,true],['copy-save-first',/先转存/,false],
    ['copy-changed',/来源/,false],['copy-reply',/原文件|原件/,false],['account',/登录/,false],
    ['stopped',/停止/,false],['pending',/读取|网络/,true]
  ]) {
    const s=stateFor('pan123')
    const source=s.source('data.txt',{failure})
    await s.copy(source)
    const [row]=await s.wait()
    assert.match(row.error,pattern)
    assert.equal(row.retryable,retryable)
    assert.ok(!row.uncertain&&!row.finished)
    assert.equal(source.disposals,1)
    assert.equal(s.writes,0)
  }
})

test('a backgrounded relay cancels the active read and starts with a different handle only on foreground',async()=>{
  const s=stateFor('pan123')
  const source=s.source()
  source.whileReading=()=>{if(source.prepares===1)s.lifecycle.onApplicationBackground()}
  await s.copy(source)
  const [paused]=await s.wait()
  assert.equal(paused.phase,'已暂停')
  assert.equal(source.cancels,1)
  assert.equal(source.disposals,1)
  assert.equal(s.writes,0)
  const first=source.handle
  s.lifecycle.onApplicationForeground()
  const [done]=await s.wait()
  assert.ok(done.finished)
  assert.equal(source.prepares,2)
  assert.notEqual(source.handle,first)
  assert.equal(source.disposals,2)
  assert.equal(s.commits,1)
})

test('removal drains, account revocation stops the selection and throttling blocks even an early manual restart',async()=>{
  for(const mode of ['remove','revoke','rate-limit']){
    const s=stateFor('pan123')
    s.q.setConcurrency(1)
    const source=s.source('a.txt')
    const next=s.source('b.txt')
    if(mode==='rate-limit'){
      let finish
      source.failure='rate-limit'
      source.cleanup=new Promise(resolve=>finish=resolve)
      await s.copy(source,next)
      await new Promise(resolve=>setImmediate(resolve))
      assert.equal(source.disposals,1)
      const other=s.q.rows().find(r=>r.name===next.name)
      assert.ok(!other.active&&other.retryable)
      s.lifecycle.onApplicationBackground()
      s.lifecycle.onApplicationForeground()
      s.q.setConcurrency(2)
      await new Promise(resolve=>setImmediate(resolve))
      assert.equal(next.prepares,0)
      s.q.start(other.id)
      await new Promise(resolve=>setImmediate(resolve))
      assert.equal(next.prepares,0)
      finish()
      const rows=await s.wait()
      assert.equal(source.prepares,1)
      assert.equal(next.prepares,1)
      assert.equal(s.commits,1)
      assert.match(rows.find(r=>r.name===source.name).error,/频繁/)
      continue
    }
    const revoke=mode==='revoke'
    let release
    source.wait=new Promise(resolve=>release=resolve)
    source.cancelRead=release
    await s.copy(source,next)
    for(let i=0;i<40&&!source.prepares;i++)await new Promise(resolve=>setImmediate(resolve))
    const id=s.q.rows().find(r=>r.name===source.name).id
    if(revoke){
      source.active=false
      s.tick()
    }else s.q.remove(id)
    const rows=await s.wait()
    assert.equal(source.cancels,1)
    assert.equal(source.disposals,1)
    assert.equal(s.commits,revoke?0:1)
    assert.equal(next.prepares,revoke?0:1)
    assert.equal(rows.find(r=>r.name===next.name).finished,!revoke)
    if(revoke)assert.match(rows.find(r=>r.id===id).error,/登录/)
    else assert.ok(!rows.some(r=>r.id===id))
  }
})

test('copy never continues to merge a prepared payload after source revocation or retries after failed cache disposal',async()=>{
  const switched=stateFor('aliyun')
  const source=switched.source()
  switched.onPut=()=>source.active=false
  await switched.copy(source)
  const [stopped]=await switched.wait()
  assert.ok(!stopped.finished&&!stopped.retryable)
  assert.equal(switched.commits,0)
  assert.equal(source.disposals,1)
  const failed=stateFor('pan123')
  const stale=failed.source('photo.jpg',{cleanupError:true})
  stale.whileReading=()=>failed.q.pause(failed.q.rows()[0].id)
  await failed.copy(stale)
  const [cleanup]=await failed.wait()
  assert.ok(!cleanup.retryable&&!cleanup.finished&&!cleanup.uncertain)
  assert.match(cleanup.error,/缓存/)
  assert.equal(failed.commits,0)
  assert.equal(stale.disposals,1)
})

test('Wi-Fi enforcement spans the prepared cache and storage PUT, cancelling before merge and allowing only a fresh retry',async()=>{
  for(const phase of ['prepared','upload','outstanding']) {
    const s=stateFor('pan123')
    let online=true
    const source=s.source('private.dat',{checkNetwork(){if(!online)throw new Error('copy-wifi')}})
    if(phase==='prepared')source.whileReading=()=>online=false
    else s.onPut=()=>{
      online=false
      if(phase==='outstanding')s.tick()
    }
    await s.copy(source)
    const [interrupted]=await s.wait()
    assert.ok(!interrupted.finished&&interrupted.retryable&&!interrupted.uncertain)
    assert.match(interrupted.error,/Wi-Fi/)
    assert.equal(s.commits,0)
    if(phase==='prepared')assert.equal(s.writes,0)
    if(phase==='outstanding')assert.equal(source.cancels,1)
    assert.equal(source.disposals,1)
    online=true
    source.whileReading=undefined
    s.onPut=undefined
    s.q.start(interrupted.id)
    const [done]=await s.wait()
    assert.ok(done.finished)
    assert.equal(s.commits,1)
    assert.equal(source.prepares,2)
    assert.equal(source.disposals,2)
  }
})

test('Wi-Fi loss during commit retains the unknown-write lock even after removal',async()=>{
  const s=stateFor('aliyun')
  let connected=true
  const source=s.source('camera.jpg',{checkNetwork(){if(!connected)throw new Error('copy-wifi')}})
  s.onCommit=()=>{connected=false;s.tick()}
  await s.copy(source)
  const [row]=await s.wait()
  assert.ok(!row.finished&&row.uncertain&&!row.retryable)
  s.q.remove(row.id)
  connected=true
  await assert.rejects(s.copy(source),/未确认/)
  assert.equal(source.disposals,1)
  assert.equal(s.commits,1)
})

test('the 123 copy queue verifies the destination listing and skips local bytes on a rapid hit',async()=>{
  const s=stateFor('pan123',{rapid:'yes'})
  const source=s.source('report.txt',{known:true})
  await s.copy(source)
  const [row]=await s.wait()
  assert.equal(row.phase,'已秒传',row.error)
  assert.ok(row.finished && row.copying)
  assert.equal(row.done,s.bytes.length)
  assert.equal(row.completed,1)
  assert.equal(s.writes,1)
  assert.equal(s.exports.length,0)
  assert.equal(source.handle,undefined)
  assert.equal(source.disposals,1)
  assert.ok(!JSON.stringify(row).includes(md5(s.bytes)))
})

test('a declined 123 probe relays once, an uncertain write never opens the byte path or retries',async()=>{
  for(const rapid of [false,'missing','wrong','ambiguous','switch']){
    const s=stateFor('pan123',{rapid})
    const source=s.source('report.txt',{known:true})
    await s.copy(source)
    const [row]=await s.wait()
    assert.equal(source.disposals,1)
    if(!rapid){
      assert.equal(row.phase,'已完成',row.error)
      assert.equal(s.writes,2)
      assert.deepEqual(Buffer.concat(s.exports),s.bytes)
      assert.equal(s.commits,1)
    }else{
      assert.equal(row.finished,false,rapid)
      assert.equal(row.uncertain,true,rapid)
      assert.equal(row.retryable,false)
      assert.equal(s.writes,1)
      assert.equal(s.exports.length,0)
      assert.equal(source.handle,undefined)
      if(rapid!=='switch')await assert.rejects(s.copy(s.source('REPORT.txt',{known:true})),/未确认/)
    }
  }
})

test('a confirmed 123 miss cannot report a successful relay against a different digest',async()=>{
  const s=stateFor('pan123')
  s.onCommit=()=>{s.remote.get(s.dir)[0].Etag='a'.repeat(32)}
  await s.copy(s.source('report.txt',{known:true}))
  const [row]=await s.wait()
  assert.equal(s.commits,1)
  assert.equal(row.finished,false)
  assert.equal(row.uncertain,true)
  assert.equal(row.retryable,false)
  assert.equal(s.writes,2)
})

function folderSource(s,children=[]) {
  const folder=(name,parent)=>({name,parent,identity:'',remote:'',async verify(check){check()}})
  const root=folder('library')
  const sub=folder('sub',root)
  const empty=folder('empty',root)
  const plan={directories:[root,sub,empty],files:children.map(file=>({
    ...folder(file.name,sub),source:file
  })),total:children.reduce((sum,item)=>sum+item.bytes,0)}
  return s.source(root.name,{folder:true,bytes:0,scans:0,plan,async scan(check){
    this.scans++
    check()
    return plan
  }})
}

test('cross-drive folder preserves empty children and copies leaf names instead of staging names or the root',async()=>{
  for(const platform of ['aliyun','pan123']){
    const s=stateFor(platform)
    const first=s.source('one.txt')
    const second=s.source('two.txt')
    const source=folderSource(s,[first,second])
    const states=[]
    s.q.watch(rows=>{if(rows.length)states.push(rows[0])})
    await s.copy(source)
    const [row]=await s.wait()
    assert.ok(row.finished&&row.folder&&row.copying,JSON.stringify(row))
    assert.deepEqual([row.completed,row.files,row.skipped,row.total,row.done],[2,2,0,26,26])
    assert.ok(states.some(r=>r.phase==='正在下载'&&r.done%13===3))
    assert.ok(states.some(r=>r.completed===0&&r.done===26))
    assert.ok(states.every(r=>r.done<=r.total))
    assert.deepEqual(s.folders,['library','sub','empty'])
    const parent=source.plan.directories[1].remote.replace(/^11:/,'')
    assert.deepEqual(s.remote.get(parent).map(item=>item.name??item.FileName),['one.txt','two.txt'])
    assert.deepEqual([source.disposals,first.disposals,second.disposals,s.commits],[1,1,1,2])
    assert.ok(source.plan.files.every(item=>item.identity))
  }
})

test('completely empty folder trees work and invalid final leaves fail before any destination write',async()=>{
  const empty=stateFor()
  await empty.copy(folderSource(empty))
  const [row]=await empty.wait()
  assert.ok(row.finished&&row.folder&&row.total===0,JSON.stringify(row))
  assert.deepEqual(empty.folders,['library','sub','empty'])
  for(const change of [{bytes:16*1024*1024*9000+1},{active:false},{name:'../bad'},{bytes:0},{folder:true}]){
    const s=stateFor()
    const first=s.source('one.txt')
    const bad=s.source('two.txt',change)
    const source=folderSource(s,[first,bad])
    await s.copy(source)
    const [row]=await s.wait()
    assert.equal(row.finished,false)
    assert.equal(s.writes,0)
    assert.equal(first.prepares,0)
    assert.equal(source.disposals,1)
  }
  const s=stateFor()
  await assert.rejects(s.copy(s.source('bad',{folder:true})))
  await assert.rejects(s.copy(s.source('bad',{folder:true,bytes:0})))
})

test('cross-drive folder merges exact directories, reports skips and never skips ambiguous targets',async()=>{
  for(const conflict of ['existing','case','directory','duplicate']){
    const s=stateFor()
    s.add('root','5','library',true)
    s.add('5','6','sub',true)
    s.add('6','7',conflict==='case'?'ONE.txt':'one.txt',conflict==='directory')
    if(conflict==='duplicate')s.add('6','8','one.txt')
    const first=s.source('one.txt')
    const second=s.source('two.txt')
    const source=folderSource(s,[first,second])
    await s.copy(source)
    const [row]=await s.wait()
    assert.deepEqual(s.folders,['empty'])
    assert.equal(first.prepares,0)
    if(conflict==='existing'){
      assert.ok(row.finished,JSON.stringify(row))
      assert.deepEqual([row.skipped,row.completed,row.files,row.done,row.total],[1,1,2,13,13])
      assert.equal(second.prepares,1)
      assert.equal(s.commits,1)
    }else{
      assert.equal(row.finished,false)
      assert.equal(second.prepares,0)
      assert.equal(s.commits,0)
    }
  }
})

test('folder resume verifies confirmed receipts before continuing, including rapid transfers',async()=>{
  for(const broken of ['','subfolder','receipt','rapid-receipt']){
    const rapid=broken==='rapid-receipt'
    const s=stateFor(rapid?'pan123':'aliyun',{rapid:rapid?'yes':false})
    const first=s.source('one.txt',{known:rapid})
    const second=s.source('two.txt',{failure:'copy-network'})
    const source=folderSource(s,[first,second])
    await s.copy(source)
    const [paused]=await s.wait()
    assert.ok(paused.retryable&&!paused.finished,JSON.stringify(paused))
    assert.equal(paused.completed,1)
    assert.equal(paused.done,13)
    assert.ok(source.plan.files[0].identity)
    const [root,sub]=source.plan.directories
    if(broken==='subfolder')s.remote.get(root.remote.slice(3))[0].file_id='wrong'
    if(broken==='receipt')s.remote.get(sub.remote.slice(3))[0].file_id='wrong'
    if(rapid)s.remote.get(sub.remote)[0].FileId='999'
    second.failure=''
    s.q.start(paused.id)
    const [done]=await s.wait()
    assert.equal(source.scans,2)
    assert.equal(first.prepares,1)
    assert.equal(second.prepares,broken?1:2)
    assert.equal(done.finished,!broken)
    assert.equal(done.retryable,false)
    assert.deepEqual(s.folders,['library','sub','empty'])
  }
})

test('folder pause or Wi-Fi loss cancels both the tree and the current leaf after earlier receipts',async()=>{
  for(const pause of [true,false]){
    const s=stateFor()
    s.q.setConcurrency(1)
    let online=true,resume
    const first=s.source('one.txt')
    const second=s.source('two.txt',{wait:new Promise(resolve=>resume=resolve),cancelRead:()=>resume()})
    const source=folderSource(s,[first,second])
    source.checkNetwork=()=>{if(!online)throw new Error('copy-wifi')}
    await s.copy(source)
    for(let i=0;i<30&&!second.prepares;i++)await new Promise(resolve=>setImmediate(resolve))
    assert.equal(second.prepares,1)
    const id=s.q.rows()[0].id
    if(pause)s.q.pause(id)
    else {online=false;s.tick()}
    const [paused]=await s.wait()
    assert.ok(paused.retryable&&!paused.uncertain)
    assert.deepEqual([source.cancels,second.cancels,source.disposals,second.disposals,s.commits],[1,1,1,1,1])
    assert.equal(paused.completed,1)
    online=true
    s.q.start(id)
    const [done]=await s.wait()
    assert.ok(done.finished&&done.done===26)
    assert.equal(first.prepares,1)
    assert.equal(second.prepares,2)
  }
})

test('uncertain folder writes lock both the root and a separate direct pick of the exact child',async()=>{
  const s=stateFor('aliyun',{lostAfter:true})
  s.q.setConcurrency(1)
  const source=folderSource(s,[s.source('one.txt'),s.source('two.txt')])
  await s.copy(source)
  const [row]=await s.wait()
  assert.ok(row.uncertain&&!row.retryable)
  s.q.remove(row.id)
  await assert.rejects(s.copy(source),/未确认/)
  s.dir=source.plan.directories[1].remote
  await assert.rejects(s.copy(s.source('one.txt')),/未确认/)
  assert.equal(s.commits,1)
})

test('a bound destination survives retries without reading the active token, events are scoped to its owner',async()=>{
  const s=stateFor('aliyun',{bound:true})
  const saved=[]
  s.q.onSaved((where,parent,owner)=>saved.push([where,parent,owner]))
  const source=s.source('bound.txt',{failure:'copy-network'})
  await s.copy(source)
  const [retry]=await s.wait()
  assert.ok(retry.retryable,JSON.stringify(retry))
  assert.equal(s.writes,0)
  assert.equal(retry.ownerId,'account-B')
  source.failure=''
  s.q.start(retry.id)
  const [row]=await s.wait()
  assert.ok(row.finished,JSON.stringify(row))
  assert.deepEqual(saved,[['aliyun','11:root','account-B']])
  assert.equal(s.commits,1)
  assert.equal(s.checked,2)
  assert.ok(!JSON.stringify(s.q.rows()).includes(access))
})

test('inactive recipient mismatch, removal and loss of confirmation never redirect or repeat a copy',async()=>{
  for(const mode of ['subject','reading','committing']){
    const s=stateFor('aliyun',{bound:true})
    if(mode==='subject')s.mismatch=true
    const file=s.source('private.txt')
    const saved=[]
    s.q.onSaved((...args)=>saved.push(args))
    if(mode==='reading')file.whileReading=()=>{s.usable=false;s.tick()}
    if(mode==='committing')s.onCommit=()=>{s.usable=false;s.tick()}
    await s.copy(file)
    const [row]=await s.wait()
    assert.equal(row.finished,false,mode)
    assert.equal(row.retryable,false,mode)
    assert.equal(row.uncertain,mode==='committing',mode)
    s.q.start(row.id)
    assert.equal(s.commits,mode==='committing'?1:0)
    assert.equal(file.prepares,mode==='subject'?0:1)
    assert.equal(s.active,true)
    assert.deepEqual(saved,[])
  }
})
