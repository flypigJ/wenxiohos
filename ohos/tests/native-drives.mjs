import assert from 'node:assert/strict'
import { test } from 'node:test'
import { driveFixture, loadDrive } from './support/drive.mjs'

const {DriveV1, Guangya, Pan123, webChecksum} = loadDrive(
  ['drives/DriveV1.ts','drives/Guangya.ts','drives/Pan123.ets'],['DriveV1','Guangya','Pan123','webChecksum'])

for (const platform of ['xunlei','pikpak']) {
  test(platform+' traverses cursors, creates, renames and moves a selection without implicit transfer',async()=>{
    const file={id:'abc-1',kind:'drive#file',name:'demo.jpg',size:'15'}
    const {drive,calls}=driveFixture(DriveV1,platform,[
      {files:[{id:'dir',name:'folder',kind:'drive#folder'}],next_page_token:'a&b'},
      {files:[file]}, {file:{id:'fold',kind:'drive#folder'}}, {}, {}, {},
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
    assert.equal(calls[5].url.pathname,'/drive/v1/files:batchTrash')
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

test('123 retains exact file metadata and rejects unsafe numbers or non-HTTPS URLs',async()=>{
  const dir={FileId:42,FileName:'test',Type:1}
  const row={FileId:'5',FileName:'hello.txt',Type:0,Size:25,S3KeyFlag:'flag',Etag:'tag'}
  const ok={code:0}
  const fileUrl='https://download.example.org/hello.txt?foo=bar'
  const {drive,calls}=driveFixture(Pan123,'pan123',[
    {code:0,data:{InfoList:[dir],Next:'2'}}, {code:0,data:{InfoList:{list:[row]},Next:'-1'}},
    {code:0,data:{DownloadUrl:Buffer.from(fileUrl).toString('base64url')}},
    ok,ok,ok,{code:0,data:{DownloadUrl:'http://example.org/plain'}}
  ])
  const [folder,item]=await drive.list('0')
  assert.equal(calls[1].params.get('next'),'2')
  assert.equal(await drive.direct(item),fileUrl)
  assert.equal(calls[2].payload.s3keyFlag,'flag')
  await drive.writeName('0','copy.txt',item)
  await drive.change([item],folder.id)
  await drive.change([item])
  assert.equal(calls[4].payload.parentFileId,42)
  assert.equal(calls[5].payload.fileTrashInfoList[0].Etag,'tag')
  await assert.rejects(drive.change([{id:'9223372036854775807'}],'7'),/标识/)
  await assert.rejects(drive.direct(item),/HTTPS/)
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
    woEnvelope:async raw=>raw,woHeader:async(key,channel)=>({key,channel})
  })
  const good=data=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA:data}})
  const {drive,calls}=driveFixture(Wopan,'wopan',[
    good({files:[{type:'1',id:'1',fid:'external',name:'photo.png',size:32},{type:'0',id:'2',name:'archive'}]}),
    good({list:[{fid:'wrong',downloadUrl:'https://example.org/wrong'},{fid:'external',downloadUrl:'https://cdn.pan.wo.cn/photo'}]}),
    good({}),good({defaultHomeId:'home1'}),good({id:'22'}),good({fileTypes:{png:{type:'2'}}}),
    good({}),good({list:[]}),{STATUS:200,RSP:{RSP_CODE:'failed'}}
  ])
  const [file,dir]=await drive.list('0')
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
  assert.deepEqual(drive.downloadHeaders(ok),{Referer:'https://www.weiyun.com/',Cookie:'ticket=once'})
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
