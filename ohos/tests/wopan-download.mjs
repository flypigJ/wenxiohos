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
        if(reply.fail)throw new Error('network')
        const headers=reply.headers||{}
        events?.onStatusCodeReceive?.(reply.status,request)
        events?.onHeaderReceive?.(headers,request)
        reply.during?.(s)
        if(reply.size){
          const data=new ArrayBuffer(reply.size)
          request.destination?.(data)
          events?.onDataReceive?.(data,request)
        }
        if(reply.abort)throw new Error('stopped')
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

test('No fallback for share or household. A second failing node never rewrites a signed hostname',async()=>{
  const denied=scenario([listing(),ticket(),listing(),success([grant(replacement)])],[unavailable,unavailable])
  await assert.rejects(denied.get())
  assert.deepEqual(denied.edge.map(q=>q.address),[v2,replacement])
  assert.equal(denied.calls.length,4)
  const family=scenario([success({defaultHomeId:'home'}),success({familyId:'home',files:[row]}),ticket()])
  const [,area]=await family.drive.list('@spaces')
  const [file]=await family.drive.list(area.id)
  assert.equal(await family.drive.direct(file),v2)
  assert.equal(family.edge.length,0)
  const share=scenario([ticket()])
  assert.equal(await share.drive.downloadByFid(row.fid),v2)
  assert.deepEqual(share.operations(),['GetDownloadUrlV2'])
  assert.equal(share.edge.length,0)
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
