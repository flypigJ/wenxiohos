// Offline dispatcher and status-only edge probes. No user credentials or network traffic.
import assert from 'node:assert/strict'
import { woHash } from './support/wopan-hash.mjs'
import { test } from 'node:test'
import { driveFixture,loadDrive } from './support/drive.mjs'

const v2='https://hydownload.pan.wo.cn/file?sign=old'
const replacement='https://tjdownload.pan.wo.cn/file?sign=fresh%2b&k=1&k=2'
const row={id:'42',fid:'data-id',fileName:'sample.bin',type:'1',size:37,createTime:1735689600}
const success=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})
const listing=(item=row)=>success({files:item?[item]:[]})
const grant=(downloadUrl,extra={})=>({fid:row.fid,downloadUrl,...extra})
const range=(total=37)=>({status:206,headers:{'content-range':['bytes 0-0/'+total],'content-length':'1'},size:1})
const unavailable={status:503}
function scenario(replies,probes=[],version=26) {
  const s={edge:[],active:true,closed:0,cancel:0}
  const rcp={
    Request:class {constructor(address,method,headers){Object.assign(this,{address,method,headers})}},
    createSession(config){
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      const events=config.requestConfiguration.tracing?.httpEventsHandler
      return {async fetch(request){
        s.edge.push(request)
        const reply=probes.shift()
        assert.ok(reply,'unexpected probe')
        if(reply.fail){
          if(reply.timing)events?.onTimeInfo?.(reply.timing)
          if(reply.cancelled)events?.onCanceled?.()
          if(reply.status)events?.onStatusCodeReceive?.(reply.status)
          if(reply.headers)events?.onHeaderReceive?.(reply.headers)
          if(reply.size)request.destination(new ArrayBuffer(reply.size))
          reply.during?.(s)
          throw Object.assign(new Error('network'),{code:reply.code})
        }
        const headers=reply.headers||{}
        events?.onStatusCodeReceive?.(reply.status,request)
        events?.onHeaderReceive?.(headers,request)
        reply.during?.(s)
        if(reply.size){
          const data=new ArrayBuffer(reply.size)
          request.destination?.(data)
          events?.onDataReceive?.(data,request)
        }
        if(reply.abort)throw Object.assign(new Error('stopped'),{code:1007900992})
        return {statusCode:reply.status,headers}
      },cancel(){s.cancel++},close(){s.closed++}}
    }
  }
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    woHash,rcp,deviceInfo:{sdkApiVersion:version},AccountStore:{valid:()=>s.active,confirm:async()=>s.active},
    woEnvelope:async raw=>raw,woHeader:async(key,channel)=>({key,channel})
  })
  Object.assign(s,driveFixture(Wopan,'wopan',replies))
  s.operations=()=>s.calls.map(x=>x.payload.header.key)
  s.get=async()=>s.drive.direct((await s.drive.list('rootdir'))[0])
  return s
}
const ticket=()=>success({list:[grant(v2)]})

test('Wopan suppresses denied personal downloads and honors a final refusal on a share',async()=>{
  for(const patch of [{canDownload:false},{fid:''},{restricted:true},{parentDirectoryId:'wrong'}]) {
    const s=scenario([listing({...row,...patch})])
    const [file]=await s.drive.list('rootdir')
    assert.equal(file.downloadBlocked,true)
    await assert.rejects(s.drive.direct(file),/对应文件/)
    assert.deepEqual(s.operations(),['QueryAllFiles'])
  }
  for(const data of [{list:[grant(v2,{canDownload:false})]},{list:[grant(v2)],success:false},
      {list:[grant(v2,{status:'denied'})]},{list:[grant(v2,{code:403})]}]){
    const s=scenario([success(data)])
    await assert.rejects(s.drive.downloadByFid(row.fid),/未授权/)
    assert.deepEqual(s.operations(),['GetDownloadUrlV2'])
    assert.equal(s.edge.length,0)
  }
})

test('Wopan retries a verified personal file only after a terminal node outage, preserving the returned signed URL',async()=>{
  for(const legacy of [[grant(replacement)],JSON.stringify([grant(replacement)]),{list:[grant(replacement)]}]){
    const s=scenario([listing(),ticket(),listing(),success(legacy)],[unavailable,range()])
    assert.equal(await s.get(),replacement)
    assert.deepEqual(s.operations(),['QueryAllFiles','GetDownloadUrlV2','QueryAllFiles','GetDownloadUrl'])
    assert.deepEqual(s.edge.map(r=>r.address),[v2,replacement])
    assert.equal(s.closed,2)
    assert.equal(JSON.parse(s.calls[2].payload.body.param).parentDirectoryId,'rootdir')
    const params=JSON.parse(s.calls[3].payload.body.param)
    assert.deepEqual(params.fidList,['data-id'])
    assert.equal(params.spaceType,'0')
    assert.equal(params.familyId,undefined)
    assert.equal(params.type,undefined)
    for (const req of s.edge){
      assert.equal(req.method,'GET')
      assert.equal(req.headers.Range,'bytes=0-0')
      assert.equal(req.headers['Accept-Encoding'],'identity')
      assert.equal(req.headers.Referer,'https://pan.wo.cn/')
      assert.ok(!Object.keys(req.headers).some(k=>/cookie|token|authorization/i.test(k)))
    }
  }
})

test('Wopan uses an available authorized node directly, bounds a server ignoring Range and guards old SDKs',async()=>{
  for(const [version,reply] of [[18,range()],[26,range()],[26,{status:200,headers:{'Content-Length':'37'},size:37,abort:true}]]){
    const s=scenario([listing(),ticket()],[reply],version)
    assert.equal(await s.get(),v2)
    assert.equal(s.edge.length,1)
    assert.equal(s.closed,1)
    assert.equal(s.cancel,reply.abort?1:0)
    assert.equal(s.calls.length,2)
  }
})

test('auth, throttling, cancellation, malformed ranges and different content never trigger a second endpoint',async()=>{
  for(const reply of [...[301,302,401,403,404,410,416,429,451].map(status=>({status})),{fail:true},
    range(99),{...range(),size:0},{...range(),headers:{'content-range':'bytes 0-0/37','content-type':'text/html'}},
    {status:200,headers:{'content-length':'1'},size:1},
    {...unavailable,during:s=>{s.active=false}}, {...unavailable,during:s=>s.drive.close()}]) {
    const s=scenario([listing(),ticket()],[reply])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,2)
    assert.equal(s.edge.length,1)
    assert.equal(s.closed,1)
  }
})

test('Wopan refuses substituted, revoked, duplicate and restricted IDs, even with the original filename and size',async()=>{
  for(const patch of [null,{id:'wrong'},{fid:'changed'},{fileName:'other.bin'},{size:50},{type:'0'},
    {allowDownload:false},{disableDownload:true},{parentDirectoryId:'changed'},{spaceType:1},{createTime:1735689601}]){
    const s=scenario([listing(),ticket(),listing(patch&&{...row,...patch})],[unavailable])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,3)
    assert.equal(s.edge.length,1)
  }
  for(const reply of [success({list:[grant(v2,{canDownload:false})]}),success({allowDownload:false,list:[grant(v2)]}),
    success({list:[grant(v2),grant(replacement)]}),success({list:[grant(v2,{fileId:'other'})]}),
    {STATUS:'200',RSP:{RSP_CODE:'AUTH',DATA:{list:[grant(v2)]}}}]) {
    const s=scenario([listing(),reply])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,2)
    assert.equal(s.edge.length,0)
  }
})

test('Wopan cannot use a stale directory row after content replacement, deletion, permission loss, or local mutation',async()=>{
  for(const patch of [null,{fid:'different'},{canDownload:false}]){
    const s=scenario([listing(),listing(patch&&{...row,...patch}),ticket()])
    const [old]=await s.drive.list('0')
    await s.drive.list('0')
    await assert.rejects(s.drive.direct(old))
    assert.equal(s.calls.length,2)
  }
  const s=scenario([listing(),ticket()])
  const [item]=await s.drive.list('0')
  item.name='different.bin'
  await assert.rejects(s.drive.direct(item))
  assert.equal(s.calls.length,1)
})

test('No fallback for shares. A second failing node never rewrites a signed hostname',async()=>{
  const denied=scenario([listing(),ticket(),listing(),success([grant(replacement)])],[unavailable,unavailable])
  await assert.rejects(denied.get())
  assert.deepEqual(denied.edge.map(q=>q.address),[v2,replacement])
  assert.equal(denied.calls.length,4)
  const family=scenario([success({defaultHomeId:'home'}),success({familyId:'home',files:[row]}),ticket()],[range()])
  const [,area]=await family.drive.list('@spaces')
  const [file]=await family.drive.list(area.id)
  assert.equal(await family.drive.direct(file),v2)
  assert.equal(family.edge.length,1)
  assert.equal(family.calls.length,3)
  const share=scenario([ticket()])
  assert.equal(await share.drive.downloadByFid(row.fid),v2)
  assert.deepEqual(share.operations(),['GetDownloadUrlV2'])
  assert.equal(share.edge.length,0)
})

const timing={connectTimeMs:30,tlsHandshakeTimeMs:50,preTransferTimeMs:51,startTransferTimeMs:0,redirectTimeMs:0}
const timeout={fail:true,code:1007900028,timing}
test('a confirmed post-handshake timeout with no HTTP response leaves the signed URL to the real transfer',async()=>{
  const first=scenario([listing(),ticket()],[timeout])
  assert.equal(await first.get(),v2)
  assert.deepEqual(first.operations(),['QueryAllFiles','GetDownloadUrlV2'])
  assert.equal(first.edge.length,1)
  const second=scenario([listing(),ticket(),listing(),success([grant(replacement)])],[unavailable,timeout])
  assert.equal(await second.get(),replacement)
  assert.equal(second.calls.length,4)
  assert.equal(second.edge.length,2)
})

test('no TLS, cancellation, authentication, throttling or ambiguous gateway failure is retried',async()=>{
  for(const patch of [{code:1007900035},{code:1007900060},{code:1007900992},{code:1007900007},
    {timing:undefined},{timing:{...timing,tlsHandshakeTimeMs:0}},{timing:{...timing,preTransferTimeMs:0}},
    {timing:{...timing,startTransferTimeMs:70}},{timing:{...timing,redirectTimeMs:1}},
    {cancelled:true},{headers:{}},{status:429},{size:1},{during:s=>{s.active=false}},{during:s=>s.drive.close()}]){
    const s=scenario([listing(),ticket()],[{...timeout,...patch}])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,2)
    assert.equal(s.edge.length,1)
  }
  for(const reply of [{status:503,size:3,abort:true},{status:502,size:1},
    ...[{'Retry-After':''},{'WWW-Authenticate':'Bearer'},{'Content-Type':'application/json'},
      {'X-RateLimit-Remaining':'0'},{'Content-Length':'42'},{Location:'other'}].map(headers=>({status:503,headers}))]){
    const s=scenario([listing(),ticket()],[reply])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,2)
    assert.equal(s.edge.length,1)
  }
})

const home=()=>success({defaultHomeId:'home'})
const familyListing=(entry=row,extra={})=>success({familyId:'home',spaceType:'1',files:entry?[entry]:[],...extra})
const familyTarget=async s=>{
  const [,area]=await s.drive.list('@spaces')
  return (await s.drive.list(area.id))[0]
}

test('a failed household node rechecks membership and parent, then uses only that household in the alternate API',async()=>{
  const folder={id:'parent',type:'0',name:'资料'}
  const selected={...row,parentDirectoryId:folder.id}
  const receipt={familyId:'home',spaceType:'1',fileId:row.id,fileName:row.fileName,parentDirectoryId:folder.id,size:row.size}
  const s=scenario([home(),familyListing(folder),familyListing(selected),ticket(),home(),familyListing(selected),
    success([grant(replacement,receipt)])],[unavailable,range()])
  const parent=await familyTarget(s)
  const [file]=await s.drive.list(parent.id)
  assert.equal(await s.drive.direct(file),replacement)
  assert.deepEqual(s.operations(),['FamilyUserCurrentEncode','QueryAllFiles','QueryAllFiles','GetDownloadUrlV2',
    'FamilyUserCurrentEncode','QueryAllFiles','GetDownloadUrl'])
  const args=s.calls.map(call=>JSON.parse(call.payload.body.param))
  for(const i of [1,2,5,6]){
    assert.equal(args[i].familyId,'home')
    assert.equal(args[i].spaceType,'1')
  }
  assert.equal(args[5].parentDirectoryId,folder.id)
  assert.deepEqual(args[6].fidList,[row.fid])
  assert.deepEqual(s.edge.map(q=>q.address),[v2,replacement])
})

test('household outage cannot fall through to personal space after revoke, replacement, denial or sign-out',async()=>{
  for(const [replies,steps] of [
    [[success({defaultHomeId:'other'})],4],[[success({defaultHomeId:'0'})],4],
    [[success({defaultHomeId:'home',canDownload:false})],4],
    [[home(),familyListing(null)],5],[[home(),familyListing({...row,fid:'changed'})],5],
    [[home(),familyListing({...row,fileId:'other'})],5],[[home(),familyListing({...row,fileSize:30})],5],
    [[home(),familyListing({...row,name:'different'})],5],[[home(),familyListing({...row,createTime:1735689610})],5],
    [[home(),familyListing({...row,parentDirectoryId:'other'})],5],[[home(),familyListing({...row,size:38})],5],
    [[home(),familyListing({...row,canDownload:false})],5],[[home(),familyListing(row,{spaceType:'0'})],5],
    [[home(),familyListing(row,{familyId:'other'})],5]
  ]){
    const s=scenario([home(),familyListing(),ticket(),...replies],[unavailable])
    const file=await familyTarget(s)
    await assert.rejects(s.drive.direct(file))
    assert.equal(s.calls.length,steps)
    assert.equal(s.edge.length,1)
    assert.ok(!s.operations().includes('GetDownloadUrl'))
  }
  for(const extra of [{familyId:'other'},{spaceType:'0'},{fileId:'other'},{parentDirectoryId:'other'},{size:38},
    {allowDownload:false},{code:429}]){
    const s=scenario([home(),familyListing(),ticket(),home(),familyListing(),success([grant(replacement,extra)])],[unavailable])
    await assert.rejects(s.drive.direct(await familyTarget(s)))
    assert.equal(s.calls.length,6)
    assert.equal(s.edge.length,1)
  }
  const s=scenario([home(),familyListing(),ticket(),()=>{s.active=false;return home()}],[unavailable])
  await assert.rejects(s.drive.direct(await familyTarget(s)))
  assert.equal(s.calls.length,4)
})

test('family grants are invalidated on removal even if the same home and file IDs are reissued',async()=>{
  const s=scenario([home(),familyListing(),success({defaultHomeId:'0'}),home(),familyListing()])
  const old=await familyTarget(s)
  await s.drive.list('@spaces')
  const current=await familyTarget(s)
  assert.equal(current.id,old.id)
  assert.notEqual(current.grant,old.grant)
  await assert.rejects(s.drive.direct(old))
  assert.equal(s.calls.length,5)
})

test('Wopan directory or page denials retire issued descendants but leave the folder openable',async()=>{
  const dir={id:'parent',type:'0',name:'资料'}
  for(const denied of [familyListing({...dir,canDownload:false}), familyListing(dir,{downloadBlocked:true}),
    {...familyListing(dir),allowDownload:false}]){
    const s=scenario([home(),familyListing(dir),familyListing(),denied,familyListing(),familyListing(dir),familyListing()])
    const [,root]=await s.drive.list('@spaces')
    const [folder]=await s.drive.list(root.id)
    const [prior]=await s.drive.list(folder.id)
    const [locked]=await s.drive.list(root.id)
    assert.equal(locked.downloadBlocked,true)
    await assert.rejects(s.drive.direct(prior),/空间|文件/)
    const [visible]=await s.drive.list(locked.id)
    assert.equal(visible.downloadBlocked,true)
    assert.equal(visible.grant,undefined)
    const [restored]=await s.drive.list(root.id)
    const [fresh]=await s.drive.list(restored.id)
    assert.ok(fresh.grant && fresh.grant!==prior.grant)
    await assert.rejects(s.drive.direct(prior),/空间|文件/)
    assert.equal(s.calls.length,7)
    assert.equal(s.edge.length,0)
  }
})

test('an explicit family download restriction preserves browsing and cannot be undone by a child listing',async()=>{
  for(const denied of [success({defaultHomeId:'home',canDownload:false}),{...home(),allowDownload:false},
    success({defaultHomeId:'home',familyId:'other'})]){
    const s=scenario([home(),familyListing(),denied,familyListing(),home(),familyListing()])
    const old=await familyTarget(s)
    const [,locked]=await s.drive.list('@spaces')
    assert.equal(locked.downloadBlocked,true)
    const [visible]=await s.drive.list(locked.id)
    assert.equal(visible.name,old.name)
    assert.equal(visible.downloadBlocked,true)
    await assert.rejects(s.drive.direct(old))
    await assert.rejects(s.drive.direct(visible))
    assert.equal(s.calls.length,4)
    const fresh=await familyTarget(s)
    assert.ok(fresh.grant && fresh.grant!==old.grant)
    assert.equal(s.calls.length,6)
  }
})

test('contradictory V2 or alternate responses, revoked access and failed replacement nodes stop in the same family',async()=>{
  for(const data of [{spaceType:'0'},{familyId:'different'},{canDownload:false},{success:'false'},{code:429}]){
    const s=scenario([home(),familyListing(),success({...data,list:[grant(v2)]})])
    await assert.rejects(s.drive.direct(await familyTarget(s)))
    assert.equal(s.edge.length,0)
    assert.equal(s.calls.length,3)
  }
  for(const reply of [{...home(),allowDownload:false},success({defaultHomeId:'home',familyId:'wrong'})]){
    const s=scenario([home(),familyListing(),ticket(),reply],[unavailable])
    await assert.rejects(s.drive.direct(await familyTarget(s)))
    assert.equal(s.calls.length,4)
  }
  for(const edge of [unavailable,{status:429},{status:403},{...timeout,code:1007900060},
    {...timeout,during:s=>s.drive.close()},{...timeout,during:s=>{s.active=false}}]){
    const s=scenario([home(),familyListing(),ticket(),home(),familyListing(),success([grant(replacement)])],
      [unavailable,edge])
    await assert.rejects(s.drive.direct(await familyTarget(s)))
    assert.equal(s.calls.length,6)
    assert.equal(s.edge.length,2)
    const params=JSON.parse(s.calls[5].payload.body.param)
    assert.deepEqual([params.familyId,params.spaceType],['home','1'])
  }
})

test('Wopan directory receipts cannot cross accounts with identical metadata or be reused during revalidation',async()=>{
  const first=scenario([listing()])
  const second=scenario([listing({...row,fid:'content-in-other-account'}),
    success({list:[grant(v2,{fid:'content-in-other-account'})]})],[range()])
  const [fromFirst]=await first.drive.list('0')
  await second.drive.list('0')
  await assert.rejects(second.drive.direct(fromFirst))
  assert.equal(second.calls.length,1)
  const replaced=scenario([listing(),ticket(),listing({...row,fid:'replacement'})],[
    {...unavailable,during:s=>{s.active=false}}
  ])
  await assert.rejects(replaced.get())
  assert.equal(replaced.calls.length,2)
})

test('Wopan honors explicit service restrictions, mismatched identity echoes and credential restrictions at either node',async()=>{
  for(const patch of [{size:39},{parentDirectoryId:'elsewhere'},{spaceType:'1'},{code:'403'},{forbidDownload:true}]){
    const s=scenario([listing(),success({list:[grant(v2,patch)]})],[range()])
    await assert.rejects(s.get())
    assert.equal(s.edge.length,0)
  }
  for(const fields of [{'Retry-After':'20'},{'WWW-Authenticate':'Bearer'}]){
    const s=scenario([listing(),ticket(),listing(),success([grant(replacement)])],[{...unavailable,headers:fields},range()])
    await assert.rejects(s.get())
    assert.equal(s.calls.length,2)
  }
  for(const candidate of [v2,'https://unsupported.invalid/path','https://example.pan.wo.cn/path?access_token=blocked']){
    const s=scenario([listing(),ticket(),listing(),success([grant(candidate)])],[unavailable,range()])
    await assert.rejects(s.get())
    assert.equal(s.edge.length,1)
  }
})

test('A private content revision survives a new adapter for the same account, not a changed blob or a different account',async()=>{
  const s=scenario([listing()])
  s.login.access='fixture-private-token-for-comparison'
  const [selected]=await s.drive.list('dir')
  const reopen=async (different={},access=s.login.access,dir='dir')=>{
    const {drive}=driveFixture(s.drive.constructor,'wopan',[listing({...row,...different})],{access})
    const [file]=await drive.list(dir)
    return file
  }
  const second=await reopen()
  assert.match(selected.contentRevision,/^[a-f0-9]{64}$/)
  assert.notEqual(second.grant,selected.grant)
  assert.equal(second.contentRevision,selected.contentRevision)
  for(const changed of [await reopen({fid:'changed'}),await reopen({},'changed-account'),await reopen({id:'new-id'}),
    await reopen({},s.login.access,'otherdir'),await reopen({disableDownload:true})]){
    assert.notEqual(changed.contentRevision,selected.contentRevision)
  }
  assert.ok(!JSON.stringify(selected).includes(row.fid))
  assert.ok(!JSON.stringify(selected).includes(s.login.access))
})

test('Decoded directory and node responses preserve distinct 64-bit file IDs as strings',async()=>{
  const content='9007199254740993'
  const entry='9007199254740995'
  const files=success('{"files":[{"type":"1","fileName":"long.bin","id":'+entry+',"fid":'+content+',"size":37}]}')
  const blob=success('{"list":[{"fid":'+content+',"fileId":'+entry+',"downloadUrl":"'+v2+'"}]}')
  const s=scenario([files,blob],[range()])
  const [selected]=await s.drive.list('0')
  assert.equal(selected.id,entry)
  assert.equal(await s.drive.direct(selected),v2)
  assert.deepEqual(JSON.parse(s.calls[1].payload.body.param).fidList,[content])
})
