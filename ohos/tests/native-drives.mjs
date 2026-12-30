import assert from 'node:assert/strict'
import { woHash } from './support/wopan-hash.mjs'
import { test } from 'node:test'
import { driveFixture, loadDrive } from './support/drive.mjs'

const {DriveV1, Guangya, Pan123, webChecksum} = loadDrive(
  ['drives/DriveV1.ts','drives/Guangya.ts','Pan123Content.ets','drives/Pan123.ets'],
  ['DriveV1','Guangya','Pan123','webChecksum'],{deviceInfo:{sdkApiVersion:26},rcp:{
    Request:class{},createSession:()=>({close(){},async fetch(request){
      request.destination(new ArrayBuffer(25))
      return {statusCode:206,headers:{'content-range':'bytes 0-24/25'}}
    }})
  }})

for (const platform of ['xunlei','pikpak']) {
  test(platform+' traverses cursors, creates, renames and moves a selection without implicit transfer',async()=>{
    const file={id:'abc-1',kind:'drive#file',name:'demo.jpg',size:'15'}
    const {drive,calls}=driveFixture(DriveV1,platform,[
      {files:[{id:'dir',name:'folder',kind:'drive#folder'}],next_page_token:'a&b'},
      {files:[file]}, {file:{id:'fold',kind:'drive#folder'}}, {}, {},
      ...(platform === 'xunlei' ? [{ files: [{id:'dir',name:'folder',kind:'drive#folder'},file] }] : []), {},
      {id:file.id,size:15,links:{'application/octet-stream':{url:'https://cdn.example.org/demo.jpg'}}}
    ])
    const [dir,item]=await drive.list('0')
    assert.equal(dir.folder,true)
    assert.equal(item.bytes,15)
    assert.equal(calls[0].params.get('parent_id'),'')
    assert.equal(calls[1].params.get('page_token'),'a&b')
    await drive.writeName('0','new')
    await drive.writeName('0','renamed',item)
    await drive.change([dir,item],'target')
    await drive.change([item])
    assert.equal(await drive.direct(item),'https://cdn.example.org/demo.jpg')
    assert.equal(calls[2].payload.kind,'drive#folder')
    assert.equal(calls[3].method,'PATCH')
    assert.equal(calls[4].url.pathname,'/drive/v1/files:batchMove')
    assert.deepEqual(calls[4].payload.ids,['dir','abc-1'])
    assert.equal(calls[4].payload.to.parent_id,'target')
    assert.equal(calls[platform === 'xunlei' ? 6 : 5].url.pathname,'/drive/v1/files:batchTrash')
    assert.ok(calls.every(c=>c.headers.Authorization==='Bearer sample'))
  })
  test(platform+' rejects an ambiguous session response or a changed file',async()=>{
    const {drive}=driveFixture(DriveV1,platform,[{}, {error:'captcha_required'},
      {files:[],next_page_token:'repeat'},{files:[],next_page_token:'repeat'},
      {id:'other',web_content_link:'https://cdn.example.org/different'}])
    await assert.rejects(drive.list('0'),/列表/)
    await assert.rejects(drive.list('0'),/验证/)
    await assert.rejects(drive.list('0'),/分页/)
    await assert.rejects(drive.direct({id:'abc'}),/变化/)
  })
}

test('Guangya recognizes folders and verifies asynchronous operations',async()=>{
  const {drive,calls}=driveFixture(Guangya,'guangya',[
    {files:[{fileId:'3',resType:2,dirName:'notes'}],total:2},
    {list:[{fileId:'65',resType:1,fileName:'test.pdf',fileSize:42}],total:2},
    {code:0,data:{fileId:'5'}}, {taskId:'9'}, {status:1}, {status:2,detail:{code:0}},
    {taskId:'3'}, {status:3}, {code:0,data:{signedURL:'https://download.example.org/file'}}
  ])
  const [dir,item]=await drive.list('0')
  assert.ok(dir.folder)
  assert.equal(calls[0].payload.parentId,'')
  assert.equal(calls[1].payload.page,1)
  await drive.writeName('0','docs')
  await drive.change([item],dir.id)
  assert.equal(calls[3].payload.parentId,'3')
  await assert.rejects(drive.change([item]),/未成功/)
  assert.equal(await drive.direct(item),'https://download.example.org/file')
})

test('Guangya accepts only a successful empty first page and never drops a declared next page',async()=>{
  const fixture = replies => driveFixture(Guangya,'guangya',replies).drive.list('0')
  assert.deepEqual(await fixture([{code:0,data:{}}]),[])
  for (const replies of [[{}],[{code:0}],[{code:0,data:{total:2}}],
    [{code:0,data:{list:[{fileId:'one',fileName:'one.txt'}],total:2}},{code:0,data:{}}]]) {
    await assert.rejects(fixture(replies))
  }
})

test('Guangya confirms the issued operation task, permits delayed results and fails closed on missing or wrong details',async()=>{
  const item = {id:'a',folder:false,name:'demo.txt'}
  const accepted = {code:0,data:{taskId:'work'}}
  const pending = {code:0,data:{status:1,taskId:'work'}}
  const done = {status:2,taskId:'work',detail:{code:0}}
  const slow = driveFixture(Guangya,'guangya',[accepted,...Array(79).fill(pending),{code:0,data:done}])
  await slow.drive.change([item],'target')
  assert.equal(slow.calls.length,81)
  assert.ok(slow.calls.slice(1).every(call => call.path.endsWith('/get_task_status') && call.payload.taskId === 'work'))
  for (const patch of [{taskId:'other'},{detail:{}},{detail:{code:9}},{status:null}]) {
    const s = driveFixture(Guangya,'guangya',[accepted,{code:0,data:{...done,...patch}}])
    await assert.rejects(s.drive.writeName('0','new-name',item))
    assert.equal(s.calls.length,2)
  }
})

test('123 preserves an explicitly empty personal cursor, distinguishes a missing Next and rejects repeated tokens',async()=>{
  const page = (id,extra={}) => ({code:0,data:{InfoList:[{FileId:id,FileName:'f'+id,Type:0}],...extra}})
  const s = driveFixture(Pan123,'pan123',[page(10,{Next:''}),page(11,{Next:'-1'})])
  assert.deepEqual((await s.drive.list('0')).map(row=>row.id),['10','11'])
  assert.equal(s.calls[1].params.get('next'),'')
  assert.equal(s.calls[1].params.get('Page'),'1')
  assert.equal((await driveFixture(Pan123,'pan123',[page(10)]).drive.list('0')).length,1)
  for(const next of ['', 'first']) {
    const duplicate = driveFixture(Pan123,'pan123',[page(10,{Next:next}),page(11,{Next:next})])
    await assert.rejects(duplicate.drive.list('0'),/分页/)
    assert.equal(duplicate.calls.length,2)
  }
})

test('123 retains exact file metadata and rejects unsafe numbers or non-HTTPS URLs',async()=>{
  const dir={FileId:42,FileName:'test',Type:1}
  const row={FileId:'5',FileName:'hello.txt',Type:0,Size:25,S3KeyFlag:'flag',Etag:'tag'}
  const ok={code:0}
  const fileUrl='https://download.123pan.cn/hello.txt?foo=bar'
  const {drive,calls}=driveFixture(Pan123,'pan123',[
    {code:0,data:{InfoList:[dir],Next:'2'}}, {code:0,data:{InfoList:{list:[row]},Next:'-1'}},
    {code:0,data:{DownloadUrl:Buffer.from(fileUrl).toString('base64url')}},
    {code:0,data:{DownloadUrl:'http://example.org/plain'}},
    ok,{code:0,data:{InfoList:[{...row,FileName:'copy.txt'}]}},
    ok,{code:0,data:{InfoList:[{...row,FileName:'copy.txt',ParentFileId:42}]}},ok
  ])
  const [folder,item]=await drive.list('0')
  assert.equal(calls[1].params.get('next'),'2')
  assert.equal(await drive.direct(item),fileUrl)
  assert.equal(calls[2].payload.s3keyFlag,'flag')
  await assert.rejects(drive.direct(item),/HTTPS/)
  await drive.writeName('0','copy.txt',item)
  await assert.rejects(drive.change([item],folder.id),/刷新/)
  const [renamed]=await drive.list('0')
  await drive.change([renamed],folder.id)
  await assert.rejects(drive.change([renamed]),/刷新/)
  const [moved]=await drive.list(folder.id)
  await drive.change([moved])
  assert.equal(calls[6].payload.parentFileId,42)
  assert.equal(calls[8].payload.fileTrashInfoList[0].Etag,'tag')
  assert.equal(calls[8].payload.fileTrashInfoList[0].FileName,'copy.txt')
  await assert.rejects(drive.change([{id:'9223372036854775807'}],'7'),/标识/)
  assert.match(webChecksum('/b/api/user/info',1700000000,17)['auth-value'],/^1700000000-17-[0-9a-f]+$/)
})

for(const platform of ['ilanzou','feijipan']) {
  test(platform+' separates folder and file identifiers and resolves a CDN address with no login in the URL',async()=>{
    const {RecordDisk}=loadDrive(['drives/RecordDisk.ets'],['RecordDisk'],{
      recordField:async(text,plane)=>{assert.equal(plane,platform==='feijipan'); return 'encoded'}
    })
    const ok={code:200}
    const account={code:200,map:{userId:'99'}}
    const {drive,calls}=driveFixture(RecordDisk,platform,[
      {code:200,list:[{fileType:2,folderId:10,folderName:'docs'},{fileType:1,fileId:10,fileName:'a',fileSize:2}]},
      ok,ok,ok, account,...(platform==='feijipan'?[account]:[]),{url:'https://cdn.example.org/data'}
    ])
    const [dir,item]=await drive.list('0')
    assert.equal(dir.id,'d:10')
    assert.equal(item.id,'f:10')
    assert.equal(item.bytes,2048)
    assert.equal(item.exactBytes,false)
    assert.equal(dir.exactBytes,undefined)
    assert.equal(item.bytes,2048)
    assert.equal(calls[0].params.get('folderId'),'0')
    await drive.change([dir,item],'d:42')
    assert.deepEqual(calls[1].payload,{fileIds:'10',folderIds:'10',targetId:'42'})
    await drive.writeName('0','demo',item)
    assert.deepEqual(calls[2].payload,{fileName:'demo',fileId:'10'})
    await drive.change([item])
    assert.equal(calls[3].payload.status,0)
    assert.equal(await drive.direct(item),'https://cdn.example.org/data')
    assert.equal(calls.at(-1).url.pathname,platform==='feijipan'?'/ws/file/redirect':'/unproved/file/redirect')
    assert.equal(calls.at(-1).location,true)
    await assert.rejects(drive.list('d:../'),/目录/)
  })
}

test('Tianyi personal and family listings, account checks and writes agree on explicit login expiry',async()=>{
  const {Tianyi,DriveLogin}=loadDrive(['drives/Tianyi.ts','DriveLogin.ets'],['Tianyi','DriveLogin'])
  const cases=[
    {errorCode:'UserNotLogin'}, {errorCode:'0',res_code:'CommonInvalidSessionKey'},
    {res_code:'success',code:'AccessTokenHasExpired'}, {code:'AccessTokenHasExired'},
    {code:401}, {errorCode:'InvalidSessionKey'}, {code:'SafeAccessLoginTimeout'}, {res_code:'InvalidAccessToken'}
  ]
  for (const response of cases) {
    const {drive,calls}=driveFixture(Tianyi,'tianyi',Array(5).fill(response))
    for (const run of [()=>drive.list('0'),()=>drive.list('@spaces'),()=>drive.identify(),
      ()=>drive.capacity(),()=>drive.writeName('0','new')]) {
      await assert.rejects(run,err=>DriveLogin.expired(err),JSON.stringify(response))
    }
    assert.equal(calls.length,5)
    assert.equal(calls.filter(call=>call.method==='POST').length,1)
  }
  for (const response of [{code:403},{errorCode:'PermissionDenied'},{res_code:'InvalidDeviceStatus'},
    {code:'FileTooLarge'}, {code:429}, {errorCode:'PermissionDenied',code:'UserNotLogin'}]) {
    const {drive,calls}=driveFixture(Tianyi,'tianyi',[response,response])
    await assert.rejects(drive.list('0'),err=>!DriveLogin.expired(err)&&/核对账号权限/.test(err.message))
    await assert.rejects(drive.list('@spaces'),err=>!DriveLogin.expired(err)&&/家庭云暂不可用/.test(err.message))
    assert.equal(calls.length,2)
  }
})

test('Tianyi protects system folders, checks all completed items, and rejects partial batch failure',async()=>{
  const {Tianyi}=loadDrive(['drives/Tianyi.ts'],['Tianyi'])
  const {drive,calls}=driveFixture(Tianyi,'tianyi',[
    {fileListAO:{folderList:[{id:'-10',name:'system'}],fileList:[{id:'123',name:'draft',size:55}],count:2}},
    {taskId:'move1'},{taskStatus:1},{taskStatus:4,failedCount:0,successedCount:1},
    {taskId:'remove1'},{taskStatus:4,failedCount:1,successedCount:0},
    {fileDownloadUrl:'http://download.cloud.189.cn/a?x=1&amp;y=2'}
  ])
  const [reserved,file]=await drive.list('0')
  assert.equal(calls[0].params.get('folderId'),'-11')
  await assert.rejects(drive.change([reserved]),/系统目录/)
  await assert.rejects(drive.change([file,file]),/重复/)
  await assert.rejects(drive.change([]),/选择/)
  await drive.change([file],'9')
  assert.equal(calls[1].payload.get('targetFolderId'),'9')
  assert.equal(calls[3].payload.get('taskId'),'move1')
  await assert.rejects(drive.change([file]),/未全部成功/)
  assert.equal(await drive.direct(file),'https://download.cloud.189.cn/a?x=1&y=2')
})

test('Mobile checks task detail failures, root ID, cursors and identity binding',async()=>{
  const {createHash}=await import('node:crypto')
  const crypto={createMd:algorithm=>{
    const md=createHash(algorithm)
    return {async update(v){md.update(v.data)},async digest(){return {data:md.digest()}}}
  }}
  const {Mobile}=loadDrive(['drives/Session.ets','drives/Mobile.ets'],['Mobile'],{crypto})
  const {drive,calls}=driveFixture(Mobile,'c139',[
    {items:[{fileId:'f',name:'first',size:10}],nextPageCursor:'token-2'},
    {items:[{fileId:'d',name:'folder',type:'folder'}]}, {taskId:'m'},
    {taskInfo:{status:'done'},batchFileResults:[{errCode:'0'}]},
    {taskId:'d'},{taskInfo:{status:'done'},batchFileResults:[{errCode:'7'}]},
    {downloadUrl:'https://cdn.example.com/content'}
  ].map(data=>({resultCode:'0000',data})),{cookie:true,access:'authorization=Example'})
  const [file,dir]=await drive.list('0')
  assert.equal(calls[0].payload.parentFileId,'root')
  assert.equal(calls[0].headers.Authorization,'Example')
  assert.equal(calls[0].headers.Cookie,undefined)
  assert.equal(calls[1].payload.pageInfo.pageCursor,'token-2')
  await drive.change([file],dir.id)
  assert.equal(calls[2].payload.toParentFileId,'d')
  await assert.rejects(drive.change([file]),/未全部完成/)
  assert.equal(await drive.direct(file),'https://cdn.example.com/content')
})

test('Wopan keeps the server file ID and the content ID separate and never takes the first unrelated link',async()=>{
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    rcp:{Request:class {},createSession:()=>({async fetch(req){
      req.destination(new ArrayBuffer(1))
      return {statusCode:206,headers:{'Content-Range':'bytes 0-0/32'}}
    },close(){}})},deviceInfo:{sdkApiVersion:26},AccountStore:{valid:()=>true},
    woHash,woEnvelope:async raw=>raw,woHeader:async(key,channel)=>({key,channel})
  })
  const good=data=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA:data}})
  const {drive,calls}=driveFixture(Wopan,'wopan',[
    good({files:[{type:'1',id:'1',fid:'external',name:'photo.png',size:32},{type:'0',id:'2',name:'archive'}]}),
    good({list:[{fid:'wrong',downloadUrl:'https://example.org/wrong'},{fid:'external',downloadUrl:'https://cdn.pan.wo.cn/photo'}]}),
    good({}),good({defaultHomeId:'home1'}),good({id:'22'}),good({fileTypes:{png:{type:'2'}}}),
    good({}),{STATUS:200,RSP:{RSP_CODE:'failed'}}
  ])
  const [file,dir]=await drive.list('0')
  await assert.rejects(drive.change([dir],dir.id),/自身/)
  assert.equal(calls[0].payload.header.channel,'wohome')
  assert.equal(JSON.parse(calls[0].payload.body.param).pageNum,0)
  assert.equal(await drive.direct(file),'https://cdn.pan.wo.cn/photo')
  assert.deepEqual(JSON.parse(calls[1].payload.body.param).fidList,['external'])
  await drive.change([file],dir.id)
  assert.deepEqual(JSON.parse(calls[2].payload.body.param).fileList,['1'])
  await drive.writeName('0','pictures')
  assert.equal(JSON.parse(calls[4].payload.body.param).familyId,'home1')
  await drive.writeName('0','renamed.png',file)
  assert.equal(calls[5].payload.body.key,true)
  assert.equal(JSON.parse(calls[6].payload.body.param).fileType,'2')
  await assert.rejects(drive.direct(file),/对应文件/)
  assert.equal(calls.length,7)
  await assert.rejects(drive.change([file]),/未完成/)
})

test('Weiyun checks parent, file, one-use download grant and the recipient before providing any headers',async()=>{
  const {Weiyun}=loadDrive(['drives/Session.ets','drives/Weiyun.ets'],['Weiyun'])
  const reply=body=>({ret:0,data:{rsp_header:'{"retcode":0}',rsp_body:JSON.stringify({RspMsg_body:body})}})
  const ok='https://download.weiyun.com/file'
  const fileReply=(url,id='42')=>reply({file_list:[{file_id:id,download_url:url,retcode:0,cookie_name:'ticket',cookie_value:'once'}]})
  const {drive,calls}=driveFixture(Weiyun,'weiyun',[
    reply({uin:'192',main_dir_key:'ROOT'}),
    reply({file_list:[{file_id:'42',filename:'work',file_size:'45'}],total_file_count:1,finish_flag:true}),
    fileReply(ok),fileReply(ok,'43'),fileReply('https://www.weiyun.com.example.org/steal'),
    reply({items:[{dir_key:'ROOT',pdir_key:'X'}]}),reply({items:[{dir_key:'next',pdir_key:'ROOT'}]}),
    reply({}),reply({total_file_count:45,file_list:[],finish_flag:true})
  ],{cookie:true,access:'weiyun_qq_openid=identity; wyctoken=sample'})
  const [file]=await drive.list('0')
  assert.equal(JSON.parse(calls[1].payload.req_body).ReqMsg_body['.weiyun.DiskDirListMsgReq_body'].dir_key,'ROOT')
  assert.equal(await drive.direct(file),ok)
  assert.throws(()=>drive.downloadHeaders(ok+'x'),/已更新/)
  const headers=drive.downloadHeaders(ok)
  assert.match(headers['User-Agent'],/^Mozilla\/5\.0 .*Chrome\/131\./)
  assert.deepEqual(headers,{Referer:'https://www.weiyun.com/',Cookie:'ticket=once','User-Agent':headers['User-Agent']})
  assert.throws(()=>drive.downloadHeaders(ok),/已更新/)
  await assert.rejects(drive.direct(file),/不匹配/)
  await assert.rejects(drive.direct(file),/授权不能/)
  await drive.change([file],'next')
  const moved=JSON.parse(calls[7].payload.req_body).ReqMsg_body['.weiyun.DiskDirFileBatchMoveMsgReq_body']
  assert.equal(moved.dst_pdir_key,'next')
  assert.equal(moved.src_pdir_key,'ROOT')
  assert.equal(moved.file_list[0].file_id,'42')
  await assert.rejects(drive.list('0'),/尚未完整/)
})

test('Weiyun rejects conflicting permissions and file echoes before handing out a ticket',async()=>{
  const {Weiyun}=loadDrive(['drives/Session.ets','drives/Weiyun.ets'],['Weiyun'])
  const reply=body=>({data:{rsp_header:{},rsp_body:{RspMsg_body:body}}})
  const ok='https://download.weiyun.com/file'
  const item={file_id:'42',filename:'doc',file_size:45}
  const entry={...item,download_url:ok,retcode:'0',pdir_key:'root'}
  for(const patch of [{retcode:false},{retcode:null},{retcode:''},{retcode:2},{pdir_key:'other'},
      {file_size:'46'},{file_size:'4.5e1'},{file_id:''},{filename:'old'},{can_download:0},{success:false},
      {cookie_name:'p_skey',cookie_value:'not-a-ticket'}]) {
    const {drive}=driveFixture(Weiyun,'weiyun',[
      reply({uin:'101',main_dir_key:'root'}),
      reply({file_list:[item],finish_flag:true}),
      reply({file_list:[{...entry,...patch}]})
    ],{cookie:true})
    const [file]=await drive.list('0')
    await assert.rejects(drive.direct(file),/微云/)
    assert.throws(()=>drive.downloadHeaders(ok),/已更新/)
  }
  const {drive,calls}=driveFixture(Weiyun,'weiyun',[
    reply({uin:'101',main_dir_key:'root'}),
    reply({file_list:[{...item,downloadable:false}],finish_flag:true})
  ],{cookie:true})
  const [blocked]=await drive.list('0')
  assert.equal(blocked.downloadBlocked,true)
  await assert.rejects(drive.direct(blocked),/微云/)
  assert.equal(calls.length,2)
})

test('Aliyun signs one short-lived session for the confirmed user, and keeps roots and child IDs distinct',async()=>{
  const seen=[]
  const {Aliyun}=loadDrive(['drives/Aliyun.ets'],['Aliyun'],{signDevice:async(device,user)=>{
    seen.push({device,user})
    return {publicKey:'test-pub',signature:'test-sig'}
  }})
  const account={user_id:'person',backup_drive_id:'22',resource_drive_id:'11',default_drive_id:'22'}
  const {drive,calls}=driveFixture(Aliyun,'aliyun',[
    account,{result:true},
    {items:[{type:'file',file_id:'123',name:'photo.png',size:48}],next_marker:'m2'},
    {items:[{type:'folder',file_id:'photos',name:'photos'}]},
    {items:[{type:'folder',file_id:'photos',name:'backup'}]},
    {file_id:'123',size:48,url:'https://cdn.example.org/object'},
    {responses:[{status:200,id:'0',body:{async_task_id:'moving'}}]},
    {state:'running'},{state:'success'},
    {responses:[{status:200,id:'0',body:{}},{status:200,id:'0',body:{}}]},
    {file_id:'123',size:49,url:'https://cdn.example.org/object'},
    {file_id:'123',drive_id:'22',url:'https://cdn.example.org/object'}
  ])
  const roots=await drive.list('0')
  assert.equal(roots.length,2)
  assert.equal(calls[0].headers['X-Signature'],undefined)
  await assert.rejects(drive.change([roots[1]]),/具体目录/)
  await assert.rejects(drive.writeName('0','wrong'),/具体目录/)
  const [file,dir]=await drive.list(roots[0].id)
  const [dest]=await drive.list(roots[1].id)
  assert.equal(calls[1].payload.pubKey,'test-pub')
  assert.equal(calls[2].headers['X-Signature'],'test-sig')
  assert.equal(calls[2].payload.parent_file_id,'root')
  assert.equal(calls[3].payload.marker,'m2')
  assert.deepEqual(seen,[{user:'person',device:'device'}])
  assert.notEqual(dir.id,dest.id)
  assert.equal(await drive.direct(file),'https://cdn.example.org/object')
  await drive.change([file],dest.id)
  assert.deepEqual(calls[6].payload.requests[0].body,{drive_id:'11',file_id:'123',to_drive_id:'22',
    to_parent_file_id:'photos',check_name_mode:'refuse'})
  await assert.rejects(drive.change([file,dir],dest.id),/未全部成功/)
  await assert.rejects(drive.direct(file),/原文件已变更/)
  await assert.rejects(drive.direct(file),/原文件已变更/)
  const wrong=driveFixture(Aliyun,'aliyun',[account],{subject:'other'})
  await assert.rejects(wrong.drive.list('0'),/账号已变更/)
  assert.equal(wrong.calls.length,1)
})

test('Aliyun production device session signs the expected message via the shipped MIT module',async()=>{
  const {createHash,randomBytes,createHmac}=await import('node:crypto')
  const {readFileSync}=await import('node:fs')
  const source=readFileSync(new URL('../entry/src/main/ets/cloud/drives/vendor/secp256k1.js',import.meta.url))
  assert.equal(createHash('sha256').update(source).digest('hex'),'3c634f12acf108c6b11b9501083bb9dbd0eeafdd9855c9a1106d48e37eba3372')
  const secp=await import('data:text/javascript;base64,'+source.toString('base64'))
  const crypto={
    createRandom:()=>({generateRandomSync:n=>({data:new Uint8Array(randomBytes(n))})}),
    createMd:algorithm=>{
      const md=createHash(algorithm)
      return {async update(v){md.update(v.data)},async digest(){return {data:new Uint8Array(md.digest())}}}
    },
    createSymKeyGenerator:()=>({convertKey:async k=>k.data}),
    createMac:algorithm=>{
      let mac
      return {async init(key){mac=createHmac(algorithm,key)},async update(v){mac.update(v.data)},
        async doFinal(){return {data:new Uint8Array(mac.digest())}}}
    }
  }
  const {signDevice}=loadDrive(['drives/AliDevice.ets'],['signDevice'],{crypto,...secp})
  const proof=await signDevice('test-installation','fixture')
  assert.equal(proof.signature.length,130)
  assert.equal(proof.publicKey.length,130)
  const compact=Buffer.from(proof.signature.slice(-2)+proof.signature.slice(0,-2),'hex')
  const digest=createHash('sha256').update('5dde4e1bdf9e4966b387ba58f4b3fdc3:test-installation:fixture:0').digest()
  assert.ok(secp.verify(compact,digest,Buffer.from(proof.publicKey,'hex'),{prehash:false,format:'recovered'}))
})

test('capacity is validated in bytes, preserving a legitimate zero or an overfull subscription', async()=>{
  const {capacityOf}=loadDrive([],['capacityOf'])
  assert.deepEqual(capacityOf('0','1024'),{used:0,total:1024})
  assert.deepEqual(capacityOf('5120','1024'),{used:5120,total:1024})
  for (const fields of [['','1024'],['2','0'],['1','NaN'],['1',' -1'],['-10','2'],['1','3',1,['-2']]]) {
    assert.equal(capacityOf(...fields),undefined)
  }
  for(const platform of ['xunlei','pikpak']){
    const {drive,calls}=driveFixture(DriveV1,platform,[{quota:{usage:'42',limit:'987'}}])
    assert.deepEqual(await drive.capacity(),{used:42,total:987})
    assert.equal(calls[0].path,'/drive/v1/about')
  }
  const {Tianyi}=loadDrive(['drives/Tianyi.ts'],['Tianyi'])
  assert.deepEqual(await driveFixture(Tianyi,'tianyi',[{cloudCapacityInfo:{usedSize:'3',totalSize:'7'}}]).drive.capacity(),
    {used:3,total:7})
  assert.deepEqual(await driveFixture(Guangya,'guangya',[{data:{totalSpaceSize:'37',usedSpaceSize:'9'}}]).drive.capacity(),
    {used:9,total:37})
  assert.deepEqual(await driveFixture(Pan123,'pan123',[{code:0,data:{SpaceUsed:4,SpacePermanent:10,SpaceTemp:96}}]).drive.capacity(),
    {used:4,total:106})
  const {RecordDisk}=loadDrive(['drives/RecordDisk.ets'],['RecordDisk'],{recordField:async()=>''})
  for (const platform of ['ilanzou','feijipan']) {
    const body={code:200,map:{userId:'12',usedSize:'8',totalSize:'40',vipSize:2,rewardSize:3,contractSize:7}}
    const {drive}=driveFixture(RecordDisk,platform,[body,body])
    assert.deepEqual(await drive.capacity(),{used:8192,total:(platform==='feijipan'?52:45)*1024})
  }
  const {Mobile}=loadDrive(['drives/Session.ets','drives/Mobile.ets'],['Mobile'])
  const {drive}=driveFixture(Mobile,'c139',[])
  assert.deepEqual(drive.storage({diskInfo:{usedSize:'5',freeDiskSize:'0.25',diskSize:'5'}}),{used:4980736,total:5242880})
  assert.deepEqual(drive.storage({diskSize:3,quotaList:[{usedSize:1},{usedSize:0.5}]}),{used:1572864,total:3145728})
  assert.equal(drive.storage({diskSize:3,quotaList:[{}]}),undefined)
})

test('file rows accept only the matching service’s preview metadata, never an original or a foreign URL',async()=>{
  const {thumbnail}=loadDrive([],['thumbnail'])
  const small='https://pic.yun.139.com/thumb.jpg'
  const full='https://example.invalid/original.jpg'
  assert.equal(thumbnail('c139',{thumbnailUrls:[{style:'Large',url:full},{style:'Small',url:small}]}),small)
  const tianyi='https://cloud.189.cn/thumb'
  assert.equal(thumbnail('tianyi',{icon:{smallUrl:tianyi}}),tianyi)
  assert.equal(thumbnail('weiyun',{ext_info:{thumb_url:'https://weiyun.com.evil.test/x'}}),undefined)
  assert.equal(thumbnail('pan123',{DownloadUrl:'https://yun.123pan.cn/actual'}),undefined)
  assert.equal(thumbnail('pan123',{DownloadUrl:'https://yun.123pan.cn/file_24_24'}),'https://yun.123pan.cn/file_24_24')
  const {drive}=driveFixture(DriveV1,'xunlei',[{files:[
    {kind:'drive#file',name:'i.jpg',id:'f',size:314,thumbnail_link:'https://img.xunlei.com/small'},
    {kind:'drive#folder',name:'d',id:'d',thumbnail_link:'https://img.xunlei.com/d'}
  ]}])
  const [item,folder]=await drive.list('0')
  assert.equal(item.thumbnail,'https://img.xunlei.com/small')
  assert.equal(folder.thumbnail,undefined)
})

test('Xunlei only trusts a named MD5 inside file hash metadata, never a plain hash or a folder',async()=>{
  const digest='a'.repeat(32)
  const entries=[{hash:digest},{hash:{md5:digest}},{hashes:{md5:digest}},{hash:{md5:digest},kind:'drive#folder'}]
  const files=entries.map((fields,i)=>({name:'row'+i,id:'k'+i,kind:'drive#file',...fields}))
  for(const platform of ['xunlei','pikpak']){
    const {drive}=driveFixture(DriveV1,platform,[{files}])
    const md5=platform==='xunlei'?digest:undefined
    assert.deepEqual((await drive.list('0')).map(f=>f.md5),[undefined,md5,md5,undefined])
  }
})

test('a mismatched Xunlei parent or contradictory hash aliases cannot attest the selected original',async()=>{
  const item={id:'x',kind:'drive#file',name:'x.bin',size:30,hash:{md5:'a'.repeat(32)}}
  for(const parent_id of ['other',null,'',0]){
    const {drive}=driveFixture(DriveV1,'xunlei',[{files:[{...item,parent_id}]}])
    await assert.rejects(drive.list('requested'),/目录已变化/)
  }
  const {drive}=driveFixture(DriveV1,'xunlei',[{files:[{...item,hashes:{md5:'b'.repeat(32)}}]}])
  assert.equal((await drive.list('requested'))[0].md5,undefined)
})

for (const [platform, api, web] of [
  ['ilanzou', 'https://apis.ilanzou.com', 'https://www.ilanzou.com'],
  ['feijipan', 'https://api.feijipan.com', 'https://www.feijipan.com']
]) {
  test(platform+' accepts relative and nested tickets while keeping account headers off the CDN',async()=>{
    const {RecordDisk}=loadDrive(['drives/RecordDisk.ets'],['RecordDisk'],{recordField:async()=>'encoded'})
    const account={code:200,map:{userId:'42'}}
    const {drive}=driveFixture(RecordDisk,platform,[account,...(platform==='feijipan'?[account]:[]),
      {data:{url:'/path/file.bin?sk=123'}},{code:200,url:'//cdn.example.org/file'},
      {code:403,url:'https://cdn.example.org/x'},{url:'https://cdn.example.org/file?aPp%54oken=abc'},
      {url:'https://cdn.example.org/file?q=abc%253Axyz'}, {url:'http://cdn.example.org/file'},
      {url:'https://localhost/f'}, {url:'https://127.0.0.1/f'}, {url:'https://cdn.example.org/path#frag'}
    ],{access:'abc:xyz'})
    const item={id:'f:12',name:'f',folder:false,bytes:552}
    assert.equal(await drive.direct(item),api+'/path/file.bin?sk=123')
    const cdn=await drive.direct(item)
    assert.equal(cdn,'https://cdn.example.org/file')
    const headers=drive.downloadHeaders(cdn)
    assert.equal(headers.Origin,web)
    assert.equal(headers.Referer,web+'/')
    assert.match(headers['User-Agent'],/Win64/)
    assert.deepEqual(Object.keys(headers).sort(),['Accept-Language','Origin','Referer','User-Agent'])
    for(let i=0;i<7;i++) await assert.rejects(drive.direct(item))
    await assert.rejects(drive.direct({...item,id:'d:12',folder:true}))
  })
  test(platform+' reads Location on success and redirects but never treats HTTP errors as a ticket', async()=>{
    const responses=[[200,{lOcAtIon:['/a']}],[307,{location:'//cdn.example.org/b'}],
      [401,{location:'https://cdn.example.org/c'}],[403,{location:'/d'}],[302,{Location:['/e','/f']}]]
    const {DriveTransport}=loadDrive(['drives/Transport.ets'],['DriveTransport'],{
      AccountStore:{confirm:async()=>true,valid:()=>true},
      rcp:{Request:class{},createSession:()=>({fetch:async()=>{const [statusCode,headers]=responses.shift()
        return {statusCode,headers,toString:()=>''}},close(){}})}
    })
    const http=new DriveTransport({platform,access:'sample',cookie:false})
    const send=()=>http.send({method:'GET',path:(platform==='ilanzou'?'/unproved':'/ws')+'/file/redirect?x=1',headers:{},location:true})
    assert.equal((await send()).url,'/a')
    assert.equal((await send()).url,'//cdn.example.org/b')
    await assert.rejects(send(),/登录/)
    await assert.rejects(send(),/拒绝/)
    await assert.rejects(send(),/地址/)
  })
}

test('a temporary directory cannot claim files reported under another parent by name alone',async()=>{
  for (const platform of ['xunlei','pikpak']) {
    const file = {id:'foreign',name:'demo',kind:'drive#file',size:12,parent_id:'other'}
    await assert.rejects(driveFixture(DriveV1,platform,[{files:[file]}]).drive.list('new-folder'),/目录/)
    assert.equal((await driveFixture(DriveV1,platform,[{files:[{...file,parent_id:'new-folder'}]}])
      .drive.list('new-folder'))[0].id,'foreign')
  }
  const duck = row => driveFixture(Guangya,'guangya',[{list:[{
    fileId:'file',fileName:'demo',resType:1,fileSize:12,...row}],total:1}]).drive.list('new-folder')
  for (const key of ['parentId','parentFileId','parent_id','parent_file_id']) {
    await assert.rejects(duck({parentId:'new-folder',[key]:'other'}),/目录/)
  }
  assert.equal((await duck({parentId:'new-folder'}))[0].id,'file')
})

function weiyunListing() {
  const {Weiyun}=loadDrive(['drives/Session.ets','drives/Weiyun.ets'],['Weiyun'])
  const reply=body=>({ret:0,data:{rsp_header:'{"retcode":0}',rsp_body:JSON.stringify({RspMsg_body:body})}})
  const rows=(size='45',extra={})=>reply({file_list:[{file_id:'42',filename:'work',file_size:size,...extra}],
    dir_list:[{dir_key:'d',dir_name:'folder'}],total_file_count:1,total_dir_count:1,finish_flag:true})
  const path=dir=>reply({items:[{dir_key:dir,pdir_key:'ROOT'}]})
  const responses=[reply({uin:'192',main_dir_key:'ROOT'}),rows()]
  const {drive,calls}=driveFixture(Weiyun,'weiyun',responses,{cookie:true})
  return {drive,calls,rows,path,responses,reply}
}

test('Weiyun never reinterprets an earlier selection in another parent or under replacement file metadata',async()=>{
  for(const conflict of ['move','replace','missing']){
    const {drive,calls,rows,responses,reply}=weiyunListing()
    const [folder,file]=await drive.list('A')
    responses.push(conflict==='missing'?reply({finish_flag:true}):rows(conflict==='replace'?'46':'45'))
    await drive.list(conflict==='move'?'B':'A')
    const before=calls.length
    for(const row of conflict==='replace'?[file]:[folder,file]){
      await assert.rejects(drive.change([{...row}]),/微云|变更/)
      await assert.rejects(drive.change([row],'Z'),/微云|变更/)
      await assert.rejects(drive.writeName('A','new',row),/微云|变更/)
    }
    await assert.rejects(drive.direct(file),/微云|变更/)
    assert.equal(calls.length,before)
  }
})

test('Weiyun rechecks the selection after asynchronous ancestry reads and retires a submitted row',async()=>{
  for(const op of ['delete','move','rename']){
    const {drive,calls,rows,path,responses,reply}=weiyunListing()
    const [,file]=await drive.list('A')
    let late
    responses.push(()=>new Promise(resolve=>{late=()=>resolve(path('A'))}),rows(),reply({}))
    const pending=op==='rename'?drive.writeName('A','new',file):drive.change([file],op==='move'?'Z':undefined)
    await new Promise(resolve=>setImmediate(resolve))
    await drive.list('B')
    late()
    await assert.rejects(pending,/微云|变更/)
    assert.equal(calls.length,4)
  }
  const {drive,calls,path,responses,reply}=weiyunListing()
  const [folder,file]=await drive.list('A')
  responses.push(path('A'),reply({}))
  await drive.change([{...folder},{...file}])
  const args=JSON.parse(calls.at(-1).payload.req_body).ReqMsg_body['.weiyun.DiskDirFileBatchDeleteExMsgReq_body']
  assert.equal(args.dir_list[0].pdir_key,'A')
  assert.equal(args.file_list[0].pdir_key,'A')
  await assert.rejects(drive.change([file]),/微云|变更/)
  assert.equal(calls.length,4)
})

test('Weiyun rejects stale pages and keeps newer source metadata for the same or a different parent',async()=>{
  for(const parent of ['A','B']){
    const {drive,calls,rows,path,responses,reply}=weiyunListing()
    await drive.list('A')
    const started=Promise.withResolvers()
    const delayed=Promise.withResolvers()
    responses.push(()=>{started.resolve();return delayed.promise},rows('46'),path(parent),reply({}))
    const stale=drive.list('A')
    await started.promise
    const [,file]=await drive.list(parent)
    delayed.resolve(rows('45'))
    await assert.rejects(stale,/刷新|变更/)
    await drive.change([file])
    const req=JSON.parse(calls.at(-1).payload.req_body).ReqMsg_body['.weiyun.DiskDirFileBatchDeleteExMsgReq_body']
    assert.equal(req.file_list[0].pdir_key,parent)
  }
})
