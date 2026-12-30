// In-memory descriptors and provider replies, plus the upstream Go checksum fixtures.
import test from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import {loadDrive} from './support/drive.mjs'

const read=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
const vectors=JSON.parse(readFileSync(new URL('../../test/fixtures/weiyun-upload-hashes.json',import.meta.url),'utf8'))
const code=read('uploads/WeiyunUpload.ets').replace(/^import .+$/gm,'').replace(/^export /gm,'').replace(/^@Concurrent\s*$/gm,'')
const login={platform:'weiyun',access:'uin=o12345; p_skey=private-login; wyctoken=csrf',cookie:true,device:'',subject:'12345',client:'web'}
const hash={createHash(algorithm){const h=createHash(algorithm);return {
  update:b=>h.update(new Uint8Array(b)),digest:()=>h.digest('hex')
}}}
const taskpool={async execute(fn,...args){
  const moved=structuredClone(args,{transfer:args.filter(v=>v instanceof ArrayBuffer)})
  return fn(...moved)
}}
const util={Base64Helper:class{encodeToStringSync(b){return Buffer.from(b).toString('base64')}}}
const parts=loadDrive(['uploads/WeiyunUploadHash.ts','uploads/UploadFile.ets','uploads/UploadParts.ts'],
  ['weiyunCheckpoint','validName','MAX_PART','record','field','dataRows','UploadParts'])
function loader(env={}){
  const values={hash,taskpool,util,...parts,...env}
  return new Function(...Object.keys(values),stripTypeScriptTypes(code,{mode:'transform'})+
    '\nreturn {weiyunPlan,WeiyunUpload}').apply(null,Object.values(values))
}

test('Weiyun computes exact wire metadata for the upstream Go fixtures, including aligned and short tails',async()=>{
  const {weiyunPlan}=loader()
  for(const {size,plan} of vectors){
    const bytes=Uint8Array.from({length:size},(_,i)=>(i*31+Math.floor(i/7))%256)
    let seen=0,progress=0
    const file={size,async read(offset,length){
      assert.equal(offset,seen)
      assert.ok(length>0 && length<=1048576)
      seen+=length
      return bytes.slice(offset,offset+length).buffer
    },async unchanged(){},checking(done){progress=done}}
    assert.deepEqual(await weiyunPlan(file),plan,'size '+size)
    assert.equal(seen,size)
    assert.equal(progress,size)
  }
})

function fixture(options={}){
  const email=options.login??login
  const state={calls:[],parts:[],active:true,progress:[],checks:[],bytes:[],pre:[],wifi:true}
  const account={active:()=>state.active?email:undefined,valid:v=>state.active&&v===email,confirm:async v=>state.active&&v===email}
  const parent=options.parent??'0', key=parent==='0'?'main':parent
  const size=options.size??10, name=options.name??'sample.txt'
  const row={filename:name,file_size:size,file_id:options.id??'file'}
  const rows=options.exists?[row]:[],folders=[]
  const finish=()=>{
    if(!options.noList)rows.push({...row,...options.listed})
  }
  const envelope=(body,key='data')=>{
    const payload={rsp_header:{},rsp_body:{RspMsg_body:body}}
    return key?{ret:0,[key]:payload}:payload
  }
  const answer=req=>{
    const u=new URL(req.url)
    state.calls.push(req)
    if(u.hostname==='upload.weiyun.com'){
      const form=req.body.fields
      const payload=JSON.parse(form.json)
      const piece=payload.req_body.ReqMsg_body['weiyun.UploadPieceMsgReq_body']
      state.parts.push(piece)
      const index=state.parts.length
      const bytes=new Uint8Array(form.upload.contentOrPath.content)
      state.bytes.push(...bytes)
      if(options.cancel)state.session.close()
      if(options.switched)state.active=false
      if(options.wifiLoss)state.wifi=false
      if(options.lost)throw new Error('private-login')
      if(options.collision && index===1)rows.push({...row,file_id:'stranger'})
      if(options.reply)return options.reply(index,piece,finish)
      const finished=state.bytes.length===size
      if(finished)finish()
      return envelope({'weiyun.UploadPieceMsgRsp_body':{
        upload_state:finished?2:1,ex:'next-'+index,channel:{id:0,offset:state.bytes.length}
      }},'')
    }
    const data=JSON.parse(req.body)
    if(u.pathname==='/api/v3/ftn_pre_upload'){
      const input=data.req_body.ReqMsg_body['weiyun.PreUploadMsgReq_body']
      state.pre.push(input)
      if(options.preLost)throw new Error('private-login')
      if(options.preReply)return options.preReply
      if(options.instant)finish()
      return envelope({weiyunPreUploadMsgRsp_body:{
        file_exist:!!options.instant,common_upload_rsp:{file_id:row.file_id},upload_key:'upload-only-key',ex:'first',
        channel_list:[{id:0,offset:0,len:4}],...options.pre
      }},'result')
    }
    const operation=u.pathname.split('/').at(-1)
    const args=JSON.parse(data.req_body).ReqMsg_body['.weiyun.'+operation+'MsgReq_body']
    switch(operation){
      case 'DiskUserInfoGet':return envelope({main_dir_key:'main',uin:12345})
      case 'DiskDirList':return envelope({file_list:rows,dir_list:folders,finish_flag:true,
        total_file_count:rows.length,total_dir_count:folders.length})
      case 'LibDirPathGet':return envelope({items:[{dir_key:options.wrongTarget?'stranger':key,pdir_key:'upper'}]})
      case 'DiskDirCreate':{
        state.folder=args
        const folder={dir_key:'child',dir_name:args.dir_name,pdir_key:key}
        folders.push(folder)
        return envelope({...folder,...options.folder})
      }
      default: throw new Error('unexpected RPC')
    }
  }
  const rcp={
    Request:class{constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    MultipartForm:class{constructor(fields){this.fields=fields}},
    createSession:cfg=>({
      async fetch(req){
        req.config=cfg.requestConfiguration
        const raw=JSON.stringify(answer(req))
        if(req.destination) {
          req.config.tracing.httpEventsHandler.onUploadProgress(4,2)
          req.destination(new TextEncoder().encode(raw).buffer)
        }
        return {statusCode:req.destination?(options.status??200):200,headers:{},toString:()=>raw}
      },
      close(){},cancel(){}
    })
  }
  const env={rcp,AccountStore:account,deviceInfo:{sdkApiVersion:26}}
  const drive=loadDrive(['drives/Session.ets','drives/Transport.ets','drives/Weiyun.ets'],
    ['cookieValue','DriveTransport','Weiyun'],env)
  const {WeiyunUpload}=loader({...drive,rcp})
  const {UploadSession,sendFile,uploadObjectRoute}=loadDrive(
    ['uploads/UploadFile.ets','uploads/UploadSession.ets','uploads/PersonalUpload.ets'],
    ['UploadSession','sendFile','uploadObjectRoute'],{...env,WeiyunUpload})
  const file={name,size,checking:n=>state.checks.push(n),uploading:n=>state.progress.push(n),confirming(){},
    async unchanged(){if(options.changed && state.pre.length)throw new Error('changed')},
    async read(offset,length){return Uint8Array.from({length},(_,i)=>(offset+i)%256).buffer},
    async readPart(offset,length){await this.unchanged();return this.read(offset,options.short?length-1:length)}}
  state.session=new UploadSession('weiyun',parent,email.access,()=>state.active,'',()=>state.wifi)
  state.run=()=>sendFile(state.session,file,email.access)
  state.route=uploadObjectRoute
  return state
}

test('Weiyun root and subdirectory upload confirm the raw file ID and follow shortened final block metadata',async()=>{
  for(const parent of ['0','nested-1']){
    const s=fixture({parent})
    assert.equal(await s.run(),'file')
    assert.equal(s.pre.length,1)
    assert.deepEqual(s.pre[0].common_upload_req,{ppdir_key:'upper',pdir_key:parent==='0'?'main':parent,
      file_size:10,filename:'sample.txt',file_exist_option:2,use_mutil_channel:true})
    assert.deepEqual(s.bytes,[0,1,2,3,4,5,6,7,8,9])
    assert.deepEqual(s.parts.map(p=>[p.channel.offset,p.channel.len,p.ex]),[[0,4,'first'],[4,4,'next-1'],[8,2,'next-2']])
    assert.ok(s.progress.includes(2))
    assert.equal(s.checks.at(-1),10)
    for(const request of s.calls){
      assert.equal(request.config.transfer.autoRedirect,false)
      if(request.url.startsWith('https://www.weiyun.com/')) {
        assert.equal(request.headers.Cookie,login.access)
      } else {
        assert.equal(request.url,'https://upload.weiyun.com/ftnup_v2/weiyun?g_tk=csrf&cmd=247121')
        assert.equal(request.method,'POST')
        assert.equal(request.body.fields.upload.remoteFileName,'blob')
        assert.equal(request.headers.Cookie,undefined)
        assert.equal(request.headers.Authorization,undefined)
        assert.doesNotMatch(JSON.stringify(request),/private-login|p_skey|uin=o12345/)
      }
    }
  }
})

test('instant transfer and directory creation still prove membership, exact size and no overwrite',async()=>{
  const instant=fixture({instant:true})
  assert.equal(await instant.run(),'file')
  assert.equal(instant.parts.length,0)
  assert.equal(instant.session.submitted,true)
  const folder=fixture()
  assert.equal((await folder.session.directory('new folder','')).id,'child')
  assert.deepEqual(folder.folder,{ppdir_key:'upper',pdir_key:'main',dir_name:'new folder',file_exist_option:2,create_type:1})
  const ambiguous=fixture({folder:{dir_name:'other'}})
  await assert.rejects(ambiguous.session.directory('new folder',''))
  assert.equal(ambiguous.session.submitted,true)
  for(const opts of [{exists:true},{wrongTarget:true},{name:'../folder'}]){
    const s=fixture(opts)
    await assert.rejects(s.run())
    assert.equal(s.pre.length,0)
    assert.equal(s.session.submitted,false)
  }
  for(const opts of [{instant:true,noList:true},{instant:true,listed:{file_id:'different'}},{listed:{file_size:8}},
    {instant:true,pre:{common_upload_rsp:{file_id:'file',pdir_key:'other'}}},
    {instant:true,pre:{common_upload_rsp:{file_id:'file',file_size:11}}},
    {instant:true,pre:{common_upload_rsp:{file_id:'file',filename:'other'}}}]){
    const s=fixture(opts)
    await assert.rejects(s.run())
    assert.equal(s.session.submitted,true)
  }
})

test('illegal, repeated and overlapping pieces never reach the transport; incomplete or wrong receipts fail',async()=>{
  for(const [offset,len] of [[-1,4],[10,4],[11,4],[0,0],[0,-1],[0,0.5],[0,true],[null,1],['1e0',4]]){
    const s=fixture({pre:{channel_list:[{offset,len}]}})
    await assert.rejects(s.run())
    assert.equal(s.parts.length,0)
  }
  for(const opts of [{short:true},{changed:true},{pre:{upload_key:''}},{pre:{uploaded_data_len:7}},
    {pre:{channel_list:[]}},{pre:{upload_state:9}},{pre:{file_exist:'false',channel_list:null}}]){
    const s=fixture(opts)
    await assert.rejects(s.run())
    assert.equal(s.parts.length,0)
  }
  for(const fields of [{upload_state:1,channel:{offset:0}},{upload_state:1,channel:{offset:3,len:2}},
    {upload_state:3},{upload_state:2},{upload_state:1,uploaded_data_len:9},{upload_state:0},
    {upload_state:2,file_id:'other'},{upload_state:1,common_upload_rsp:{file_size:99}}]){
    const s=fixture({reply:()=>({rsp_header:{},rsp_body:{RspMsg_body:fields}})})
    await assert.rejects(s.run())
    assert.equal(s.parts.length,1)
  }
  const conflict=fixture({collision:true})
  await assert.rejects(conflict.run(),/duplicate/)
  assert.equal(conflict.parts.length,2)
})

test('Weiyun confines errors, suppresses credential forwarding, redirects and automatic replay after submission',async()=>{
  for(const opts of [{lost:true},{preLost:true},{cancel:true},{wifiLoss:true},{switched:true},{status:307},{status:403},
    {preReply:{ret:null,data:{rsp_header:{},rsp_body:{RspMsg_body:{}}}}},
    {preReply:{ret:0,result:{rsp_header:{retcode:'bad'},rsp_body:{RspMsg_body:{}}}}},
    {reply:()=>({rsp_header:{cmd:247120},rsp_body:{RspMsg_body:{upload_state:2}}})}]){
    const s=fixture(opts)
    await assert.rejects(s.run(),error=>!error.message.includes('private-login'))
    assert.equal(s.session.submitted,true)
    assert.equal(s.pre.length,1)
    assert.ok(s.parts.length<=1)
  }
  assert.throws(()=>fixture({login:{...login,access:'uin=o12345; wyctoken=csrf%26redirect%3Dbad'}}))
  const {route}=fixture()
  const url='https://upload.weiyun.com/ftnup_v2/weiyun?g_tk=csrf&cmd=247121'
  assert.equal(route('weiyun','POST',url),true)
  assert.equal(route('weiyun','GET',url),false)
  for(const bad of [url.replace('https:','http:'),url.replace('weiyun.com','weiyun.com.invalid'),
    url.replace('upload.','www.'),url+'&redirect=1',url.replace('247121','247120'),url.replace('csrf','a%26b')]){
    assert.equal(route('weiyun','POST',bad),false)
  }
})

test('nested service envelopes, acknowledged prior bytes and disjoint channel offsets stay bound to the same file',async()=>{
  const file={file_id:'file',file_size:10,filename:'sample.txt',pdir_key:'main'}
  const pre={upload_key:'key',common_upload_rsp:file,uploaded_data_len:3,channel_list:[{id:2,offset:3,len:4}]}
  const preReply={result:JSON.stringify({rsp_header:'{"retcode":"0","cmd":247120}',rsp_body:JSON.stringify({RspMsg_body:{
    '.weiyun.PreUploadMsgRsp_body':{weiyunPreUploadMsgRsp_body:pre}
  }})})}
  const s=fixture({preReply,reply:(i,piece,finish)=>{
    if(i===2)finish()
    return {rsp_header:{cmd:247121},rsp_body:{RspMsg_body:{'weiyun.UploadPieceMsgRsp_body':{
      upload_state:i===1?1:2,uploaded_data_len:i===1?7:10,channel:{offset:7},common_upload_rsp:file
    }}}}
  }})
  assert.equal(await s.run(),'file')
  assert.deepEqual(s.bytes,[3,4,5,6,7,8,9])
  assert.deepEqual(s.parts.map(row=>row.channel.id),[2,2])
  const invalid=fixture({instant:true,pre:{error_code:777}})
  await assert.rejects(invalid.run())
  assert.equal(invalid.session.submitted,true)
})
