// Offline contracts for the personal createShare mutations in lib/data/providers.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import {createHash} from 'node:crypto'
import {driveFixture,loadDrive} from './support/drive.mjs'

const names=['DriveV1','Aliyun','Pan123','Guangya','Tianyi','Mobile','RecordDisk']
const files=['drives/Session.ets','drives/DriveV1.ts','drives/Aliyun.ets','drives/Pan123.ets',
  'drives/Guangya.ts','drives/Tianyi.ts','drives/Mobile.ets','drives/RecordDisk.ets']
const {DriveV1,Aliyun,Pan123,Guangya,Tianyi,Mobile,RecordDisk,shareReceipt,checkShare,canCreateShare,
  sharePeriods,serverShareCode,shareLimit}=loadDrive(files,[...names,'shareReceipt','checkShare','canCreateShare',
    'sharePeriods','serverShareCode','shareLimit'],{
    signDevice:async()=>({publicKey:'mock',signature:'synthetic'}),
    recordField:async()=>'encoded',
    crypto:{createMd(algorithm){
      const hash=createHash(algorithm)
      return {update:async value=>hash.update(value.data),digest:async()=>({data:hash.digest()})}
    }}
  })
const item=(id,folder=false)=>({id,folder,name:folder?'分类':'旅行.mp4',bytes:5,download:'not-for-sharing',grant:'private-grant'})
const rows=[item('7'),item('12',true)]
const pass='aB23'
const text=(url,code=pass)=>url+' 提取码：'+code

test('capabilities reject invalid duration, code, empty/duplicate selection and locked spaces before any write',async()=>{
  for(const id of ['ilanzou','wopan','weiyun','github','unknown']){
    assert.equal(canCreateShare(id),false)
    assert.deepEqual(sharePeriods(id),[])
    assert.equal(shareLimit(id),0)
  }
  for (const id of ['lanzou','ctfile']) {
    assert.equal(canCreateShare(id),true)
    assert.deepEqual(sharePeriods(id),[])
    assert.equal(shareLimit(id),1)
    assert.throws(()=>checkShare(id,[item('5')],pass,7),/不支持/)
    assert.throws(()=>shareReceipt(id,pass,7,{url:'https://www.'+id+'.com/s/abc'}),/未确认/)
  }
  assert.equal(shareLimit('feijipan'),5)
  for(const [Type,id] of [[DriveV1,'pikpak'],[DriveV1,'xunlei'],[Aliyun,'aliyun'],[Pan123,'pan123'],[Guangya,'guangya'],
    [Tianyi,'tianyi'],[Mobile,'c139'],[RecordDisk,'feijipan']]){
    const {drive,calls}=driveFixture(Type,id,[])
    const automatic=['c139','tianyi'].includes(id)
    const code=automatic?'':pass
    assert.equal(serverShareCode(id),automatic)
    assert.deepEqual(sharePeriods(id),id==='tianyi'?[1,7,0]:[1,7,30,0])
    for(const invalid of [[],[rows[0],rows[0]],[item('0')],[item('@family:1')],[{...item('3'),readOnly:true}],
      [{...item('4'),space:true}],[{...item('5'),spaceId:'@family'}]]){
      await assert.rejects(drive.share(invalid,code,7))
    }
    for(const days of [-1,2,NaN,'0',null]) await assert.rejects(drive.share(rows,code,days))
    await assert.rejects(drive.share(rows,automatic?pass:'',1))
    await assert.rejects(drive.share(rows,'a3?b',7))
    assert.equal(calls.length,0)
  }
  assert.throws(()=>checkShare('quark',[...rows,rows[0]],pass,1))
  assert.throws(()=>checkShare('uc',rows,pass,31))
  assert.throws(()=>checkShare('pan115',rows,'',7))
  const loggedOut=driveFixture(DriveV1,'pikpak',[],{access:''})
  await assert.rejects(loggedOut.drive.share(rows,pass,7))
  assert.equal(loggedOut.calls.length,0)
})

test('Public links require an explicit supported choice and cannot report a protected receipt',async()=>{
  for(const id of ['baidu','pan115','xunlei','tianyi','c139']) {
    const row=item(id==='baidu'?'/a':'7')
    assert.throws(()=>checkShare(id,[row],'',7,{access:'public'}))
  }
  const options={access:'public',title:'合辑'}
  for (const id of ['quark','uc','aliyun','pan123','pikpak','guangya','feijipan']) {
    assert.throws(()=>checkShare(id,rows,pass,7,options))
    assert.throws(()=>checkShare(id,rows,'',7,{access:'server'}))
    assert.throws(()=>checkShare(id,rows,'',7,{access:'random'}))
    assert.throws(()=>checkShare(id,rows,'',7,{access:'unknown'}))
  }
  const url='https://mypikpak.com/s/safe'
  const pub={share_url:url,expiration_days:-1,share_to:'publiclink',pass_code_option:'NOT_REQUIRED'}
  const pik=driveFixture(DriveV1,'pikpak',[pub,{share_url:url,pass_code:'abcde12345'}])
  assert.equal(await pik.drive.share(rows,'',0,options),url)
  assert.deepEqual(pik.calls[0].payload,{file_ids:['7','12'],expiration_days:-1,
    share_to:'publiclink',pass_code_option:'NOT_REQUIRED'})
  for (const code of ['','abc','abcd1234abc']) await assert.rejects(pik.drive.share(rows,code,0))
  assert.equal(await pik.drive.share(rows,'abcde12345',0),text(url,'abcde12345'))
  assert.equal(pik.calls[1].payload.custom_pass_code,'abcde12345')
  for(const patch of [{share_to:'encryptedlink'},{pass_code:'a123'},{pass_code_option:'REQUIRED'},
    {share_url:url+'?pwd=a123'},{expiration_days:7},{file_ids:['1']}]) {
    const bad=driveFixture(DriveV1,'pikpak',[{...pub,...patch}])
    await assert.rejects(bad.drive.share(rows,'',0,options))
    assert.equal(bad.calls.length,1)
  }
})

test('Xunlei can request a service code without silently accepting a public, stale or missing code',async()=>{
  const url='https://pan.xunlei.com/s/list'
  const options={access:'server',title:'合辑'}
  const fixtures=[{pass_code:pass,expiration_days:'-1'},{share_url:url+'?pass_code='+pass},{},
    {pass_code:'aB12',share_url:url+'?pass_code=other'},{pass_code:pass,share_to:'publiclink'}]
  const s=driveFixture(DriveV1,'xunlei',fixtures.map(item=>({share_url:url,...item})))
  assert.equal(await s.drive.share(rows,'',0,options),text(url))
  assert.equal(await s.drive.share(rows,'',0,options),text(url))
  assert.equal(s.calls[0].payload.title,options.title)
  assert.equal(s.calls[0].payload.expiration_days,'-1')
  assert.equal('pass_code' in s.calls[0].payload.params,false)
  for(let i=0;i<3;i++) await assert.rejects(s.drive.share(rows,'',0,options))
  assert.equal(s.calls.length,5)
})

test('Aliyun, 123, Guangya and Feijipan map explicit long-lived and no-code requests independently',async()=>{
  const opts={access:'public',title:'合辑'}
  const ali=driveFixture(Aliyun,'aliyun',[{user_id:'alt',resource_drive_id:'11',backup_drive_id:'22'}, {result:true},
    {share_id:'ok',expiration:'',share_pwd:''},{share_id:'bad',expiration:'2026-01-01T08:00:00Z'}],
    {device:'secondary',subject:'alt'})
  await ali.drive.list('0')
  assert.equal(await ali.drive.share([item('11:a')],'',0,opts),'https://www.alipan.com/s/ok')
  assert.equal(ali.calls.at(-1).payload.share_name,opts.title)
  assert.equal(ali.calls.at(-1).payload.share_pwd,'')
  assert.equal(ali.calls.at(-1).payload.expiration,'')
  await assert.rejects(ali.drive.share([item('11:a')],'',0,opts))
  const expiry='2099-12-12T08:00:00+08:00'
  const pn=driveFixture(Pan123,'pan123',[panListing(),{code:0,data:{ShareKey:'ok',expiration:expiry}},
    {code:0,data:{ShareKey:'bad',sharePwd:'a123'}},{code:0,data:{ShareKey:'bad',expiration:''}}])
  const listed=await pn.drive.list('0')
  assert.equal(await pn.drive.share(listed,'',0,opts),'https://www.123pan.com/s/ok')
  assert.equal(pn.calls[1].payload.shareName,opts.title)
  assert.equal(pn.calls[1].payload.expiration,expiry)
  assert.equal('sharePwd' in pn.calls[1].payload,false)
  await assert.rejects(pn.drive.share(listed,'',0,opts))
  await assert.rejects(pn.drive.share(listed,'',0,opts))
  const gy=driveFixture(Guangya,'guangya',[{code:0,data:{shareId:'ok',shareType:0,validateDuration:0}},
    {code:0,data:{shareId:'bad',shareType:1}}])
  assert.equal(await gy.drive.share(rows,'',0,opts),'https://www.guangyapan.com/s/ok')
  assert.equal(gy.calls[0].payload.title,opts.title)
  assert.equal(gy.calls[0].payload.validateDuration,0)
  assert.equal(gy.calls[0].payload.shareType,0)
  assert.equal(gy.calls[0].payload.code,'')
  await assert.rejects(gy.drive.share(rows,'',0,opts))
  const url='https://www.feijipan.com/#/s/AB12'
  const fp=driveFixture(RecordDisk,'feijipan',[{code:200,shareUrl:url,term:0},{code:200,shareUrl:url,term:7}])
  assert.equal(await fp.drive.share([item('f:42')],'',0,opts),url)
  assert.equal(fp.calls[0].payload.term,0)
  assert.equal(fp.calls[0].payload.code,'')
  await assert.rejects(fp.drive.share([item('f:42')],'',0,opts))
})

test('Xunlei and PikPak require the service-confirmed code and a matching protected link, with no retry',async()=>{
  for(const id of ['xunlei','pikpak']){
    const url=(id==='xunlei'?'https://pan.xunlei.com':'https://mypikpak.com')+'/s/created'
    const reply={share_url:url+'?pass_code='+pass,share_id:'created',pass_code:pass,expiration_days:7}
    const {drive,calls}=driveFixture(DriveV1,id,[reply])
    assert.equal(await drive.share(rows,pass,7),text(url))
    assert.equal(calls.length,1)
    assert.equal(calls[0].method,'POST')
    assert.equal(calls[0].path,'/drive/v1/share')
    assert.deepEqual(calls[0].payload.file_ids,['7','12'])
    assert.doesNotMatch(calls[0].body,/private-grant|not-for-sharing/)
    if(id==='xunlei'){
      assert.equal(calls[0].payload.expiration_days,'7')
      assert.equal(calls[0].payload.params.pass_code,pass)
    }else{
      assert.equal(calls[0].payload.expiration_days,7)
      assert.equal(calls[0].payload.custom_pass_code,pass)
      assert.equal(calls[0].payload.share_to,'encryptedlink')
      assert.equal(calls[0].payload.pass_code_option,'REQUIRED')
    }
    for(const patch of [{pass_code:'x9Y8'},{share_url:url,pass_code:undefined},{share_to:'publiclink'},
      {expiration_days:-1},{file_ids:['7']},{share_id:'wrong'},{pass_code_option:'NOT_REQUIRED'},
      {share_url:url+'?pwd=other'},{error_code:500},{success:false}]){
      const rejected=driveFixture(DriveV1,id,[{...reply,...patch}])
      await assert.rejects(rejected.drive.share(rows,pass,7))
      assert.equal(rejected.calls.length,1)
    }
  }
})

test('Aliyun uses one writable space, local file IDs and a bounded UTC expiry',async()=>{
  const {drive,calls}=driveFixture(Aliyun,'aliyun',[
    {user_id:'person',resource_drive_id:'11',backup_drive_id:'22'}, {result:true},
    {share_id:'Created123',share_pwd:pass,drive_id:'11',file_id_list:['a','b']},
    {share_id:'mismatch',expiration:''},{share_id:'mismatch',drive_id:'22'}])
  await drive.list('0')
  for(const selection of [[item('11:a'),item('22:b')],[item('11:root')],[item('unknown:a')],
    [{...item('11:a'),spaceId:'22:root'}]]) await assert.rejects(drive.share(selection,pass,7))
  assert.equal(calls.length,1)
  const targets=[item('11:a'),item('11:b',true)]
  const before=Date.now()
  assert.equal(await drive.share(targets,pass,7),text('https://www.alipan.com/s/Created123'))
  const created=calls.at(-1)
  assert.equal(created.path,'/adrive/v2/share_link/create')
  assert.equal(created.payload.drive_id,'11')
  assert.deepEqual(created.payload.file_id_list,['a','b'])
  assert.equal(created.payload.share_pwd,pass)
  const sent=Date.parse(created.payload.expiration)-7*86400000
  assert.ok(sent>=before && sent<=Date.now())
  await assert.rejects(drive.share(targets,pass,7))
  await assert.rejects(drive.share(targets,pass,7))
})

function panListing() {
  return {code:0,data:{InfoList:rows.map(f=>({FileId:f.id,FileName:f.name,Size:f.bytes,Type:f.folder?1:0}))}}
}

test('123 keeps exact scalar and batch IDs, never rounds an ID or defaults to permanent',async()=>{
  const {drive,calls}=driveFixture(Pan123,'pan123',[panListing(),{code:0,data:{ShareKey:'created'}},
    {code:0,data:{shareLinkList:{list:['https://www.123684.com/s/alt']}}},{code:0,data:{ShareKey:'new',sharePwd:'other'}}])
  await assert.rejects(drive.share([item('9223372036854775807')],pass,1))
  await assert.rejects(drive.share([item('0007')],pass,1))
  assert.equal(calls.length,0)
  await assert.rejects(drive.share(rows,pass,1),/刷新/)
  const listed=await drive.list('0')
  const before=Date.now()
  assert.equal(await drive.share([listed[0]],pass,1),text('https://www.123pan.com/s/created'))
  assert.equal(await drive.share(listed,pass,30),text('https://www.123684.com/s/alt'))
  assert.equal(calls[1].payload.fileIdList,7)
  assert.deepEqual(calls[2].payload.fileIdList,[7,12])
  for(const [i,c] of calls.slice(1).entries()){
    assert.equal(c.path,'/b/api/share/create')
    assert.equal(c.payload.sharePwd,pass)
    assert.equal(c.payload.fillPwdSwitch,0)
    assert.match(c.payload.expiration,/\+08:00$/)
    const sent=Date.parse(c.payload.expiration)-(i===0?1:30)*86400000
    assert.ok(sent>=before-1000 && sent<=Date.now())
  }
  await assert.rejects(drive.share(listed,pass,7))
})

test('Guangya and Feijipan issue private links and reject unsupported scopes and public confirmations',async()=>{
  const gy=driveFixture(Guangya,'guangya',[{code:0,data:{shareUrl:'https://www.guangyapan.com/s/ok',code:pass}},
    {code:0,data:{shareId:'no',shareType:0}},{code:0,data:{shareId:'no',validateDuration:0}}])
  assert.equal(await gy.drive.share(rows,pass,7),text('https://www.guangyapan.com/s/ok'))
  assert.equal(gy.calls[0].path,'/userres/v1/share_file')
  assert.equal(gy.calls[0].payload.validateDuration,7)
  assert.equal(gy.calls[0].payload.code,pass)
  assert.equal(gy.calls[0].payload.autoFillCode,false)
  assert.equal(gy.calls[0].payload.shareType,1)
  await assert.rejects(gy.drive.share(rows,pass,7))
  await assert.rejects(gy.drive.share(rows,pass,7))
  const url='https://www.feijipan.com/#/s/AB12'
  const fp=driveFixture(RecordDisk,'feijipan',[{code:200,shareUrl:url}])
  await assert.rejects(fp.drive.share(Array.from({length:6},(_,i)=>item('f:'+(i+1))),pass,1))
  await assert.rejects(fp.drive.share([item('d:1')],pass,1))
  assert.equal(fp.calls.length,0)
  assert.equal(await fp.drive.share([item('d:2',true),item('f:2')],pass,1),text(url))
  assert.equal(fp.calls[0].url.pathname,'/app/share/url')
  assert.equal(fp.calls[0].payload.fileIds,'2')
  assert.equal(fp.calls[0].payload.folderIds,'2')
  assert.equal(fp.calls[0].payload.term,1)
  assert.equal(fp.calls[0].payload.code,pass)
})

test('Tianyi uses its single GET and batch JSON contracts and requires a real access code',async()=>{
  const single={url:'https://cloud.189.cn/t/Single',accessCode:'b2C3'}
  const multi={url:'https://cloud.189.cn/t/Batch',accessCode:'d4E5'}
  const {drive,calls}=driveFixture(Tianyi,'tianyi',[{shareLinkList:[single]},{code:'success',data:multi},
    {data:{...multi,accessCode:''}},{shareLinkList:[{...single,fileId:'99'}]}])
  for(const bad of [[rows,'',30],[rows,pass,7],[[item('-11')],'',1]]) await assert.rejects(drive.share(...bad))
  assert.equal(calls.length,0)
  assert.equal(await drive.share([rows[0]],'',1),text(single.url,single.accessCode))
  assert.equal(calls[0].method,'GET')
  assert.equal(calls[0].url.pathname,'/api/open/share/createShareLink.action')
  assert.equal(calls[0].params.get('shareType'),'3')
  assert.equal(calls[0].params.get('expireTime'),'1')
  assert.equal(await drive.share(rows,'',7),text(multi.url,multi.accessCode))
  assert.equal(calls[1].url.pathname,'/api/open/share/createBatchShare.action')
  assert.deepEqual(calls[1].payload,{fileIdList:['7','12'],shareType:3,expireTime:7})
  await assert.rejects(drive.share(rows,'',7))
  await assert.rejects(drive.share([rows[0]],'',1))
})

test('Tianyi only uses 2099 on an explicit long-lived request and Mobile omits its period',async()=>{
  const row={url:'https://cloud.189.cn/t/Single',accessCode:'b2C3',expireTime:2099}
  const ty=driveFixture(Tianyi,'tianyi',[{shareLinkList:[row]},{code:'success',data:row},{shareLinkList:[row]}])
  assert.equal(await ty.drive.share([rows[0]],'',0),text(row.url,row.accessCode))
  assert.equal(await ty.drive.share(rows,'',0),text(row.url,row.accessCode))
  assert.equal(ty.calls[0].params.get('expireTime'),'2099')
  assert.equal(ty.calls[1].payload.expireTime,2099)
  await assert.rejects(ty.drive.share([rows[0]],'',7))
  const url='https://yun.139.com/shareweb/#/w/i/share'
  const reply=patch=>({code:'0',data:{getOutLinkRes:{getOutLinkResSet:[{linkUrl:url,passwd:pass,...patch}]}}})
  const access='authorization=Basic%20'+encodeURIComponent(Buffer.from('pc:fixture-user:test').toString('base64'))
  const mobile=driveFixture(Mobile,'c139',[reply({}),reply({period:7})],{cookie:true,access})
  assert.equal(await mobile.drive.share(rows,'',0,{title:'出游'}),text(url))
  assert.equal('period' in mobile.calls[0].payload.getOutLinkReq,false)
  assert.equal(mobile.calls[0].payload.getOutLinkReq.dedicatedName,'出游')
  await assert.rejects(mobile.drive.share(rows,'',0))
})

test('Mobile shares the personal IDs only and never supplies a guessed password',async()=>{
  const url='https://yun.139.com/shareweb/#/w/i/share'
  const reply=patch=>({code:'0',data:{getOutLinkRes:{getOutLinkResSet:[{linkUrl:url,passwd:'Ax12',...patch}]}}})
  const access='authorization=Basic%20'+encodeURIComponent(Buffer.from('pc:fixture-user:test').toString('base64'))+'; skey=fixture'
  const {drive,calls}=driveFixture(Mobile,'c139',[reply({}),reply({passwd:undefined}),reply({encrypt:0})],{cookie:true,access})
  await assert.rejects(drive.share(rows,pass,30))
  await assert.rejects(drive.share([{...rows[0],spaceId:'@mobile:family'}],'',30))
  assert.equal(calls.length,0)
  assert.equal(await drive.share(rows,'',30),text(url,'Ax12'))
  assert.equal(calls[0].path,'/orchestration/personalCloud-rebuild/outlink/v1.0/getOutLink')
  const req=calls[0].payload.getOutLinkReq
  assert.equal(req.encrypt,1)
  assert.equal(req.period,30)
  assert.equal(req.passcode,undefined)
  assert.deepEqual(req.coIDLst,['7'])
  assert.deepEqual(req.caIDLst,['12'])
  assert.deepEqual(req.commonAccountInfo,{account:'fixture-user',accountType:1})
  await assert.rejects(drive.share(rows,'',30))
  await assert.rejects(drive.share(rows,'',30))
})

test('receipts never expose off-site redirects, personal pages, embedded credentials or conflicting codes',()=>{
  for(const url of ['https://pan.baidu.com.evil/s/1abc','https://pan.baidu.com@other.invalid/s/1abc',
    'https://pan.baidu.com:8080/s/1abc','https://pan.baidu.com/s/1abc?pwd=nope','https://pan.baidu.com/s/1abc#account',
    'https://pan.baidu.com/s/1abc?token=private','https://pan.baidu.com/login','https://pan.baidu.com/s/../account']){
    assert.throws(()=>shareReceipt('baidu',pass,7,{url}))
  }
  assert.equal(shareReceipt('baidu',pass,7,{url:'https://pan.baidu.com/s/1abc?pwd='+pass}),text('https://pan.baidu.com/s/1abc'))
  assert.throws(()=>shareReceipt('pan123',pass,7,{url:'https://www.1230000000.com/s/alt'}))
  assert.throws(()=>shareReceipt('pan123',pass,7,{url:'https://www.123684.com.evil/s/alt'}))
  for(const id of ['quark','uc']){
    const url=(id==='quark'?'https://pan.quark.cn':'https://drive.uc.cn')+'/s/public-1'
    assert.equal(shareReceipt(id,pass,7,{url}),text(url))
    assert.throws(()=>shareReceipt(id,pass,7,{url,id:'other'}))
  }
})

function shareSheet(platform, change = false) {
  const src=readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const methods=['liveFile','checkedWrite<T>','sendShare','shareReady','closeSheet','finishSheet','clearSelection','parent','canShare','readOnly'].map(name=>{
    const pos=src.search(new RegExp('^  private (?:async )?'+name+'\\(','m'))
    assert.ok(pos>=0,name)
    return src.slice(pos,src.indexOf('\n  }',pos)+4)
  }).join('\n')
  const caps=['core/Providers.ts','core/Links.ts','cloud/ShareCapabilities.ts'].map(file=>
    readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
      .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
  const key=readFileSync(new URL('../entry/src/main/ets/cloud/Files.ts',import.meta.url),'utf8').match(/function fileKey\([^]*?\n\}/)[0]
  const make=new Function('AccountStore','touchFeedback',
    stripTypeScriptTypes(caps+'\n'+key+'\nconst BATCH_SHARE_LIMIT=100\nclass Sheet {\n'+methods+'\n}',{mode:'transform'})+'\nreturn new Sheet()')
  const state={valid:true,writes:[],copies:[],messages:[],copyOK:false,space:'89'}
  const panel=make({watching:()=>()=>state.valid},()=>{})
  const issue=async (type,args)=>{
    state.writes.push([type,...args])
    if(state.revoke)state.valid=false
    if(state.error)throw new Error(state.error)
    await state.wait
    return 'https://example.invalid/file 提取码：aB12'
  }
  const account={uploadSpace:()=>state.space,shareLink:(...args)=>issue('link',args),shareBatch:(...args)=>issue('timed',args)}
  const text=platform==='ctfile'||platform==='lanzou'&&!change?'':pass
  Object.assign(panel,{account,mode:'分享',sheetVisible:true,link:{platform},stack:[item('p',true)],drive:true,items:[item('5')],targets:[item('5')],
    pending:false,days:7,changeShareCode:change,text,issuedShare:'',listingCurrent:()=>state.valid,
    onCopy:async result=>{state.copies.push(result);if(state.copyThrows)throw Error('clipboard');return state.copyOK},
    toast:message=>state.messages.push(message),failure:error=>state.messages.push(error.message)})
  return {panel,state}
}

test('the share sheet retries only clipboard access after a successful provider reply',async()=>{
  for(const [platform,change] of [['quark',false],['ctfile',false],['lanzou',false],['lanzou',true]]) {
    const {panel,state}=shareSheet(platform,change)
    let finish
    state.wait=new Promise(r=>{finish=r})
    state.copyThrows=change
    await Promise.resolve()
    const initial=panel.sendShare()
    await panel.sendShare()
    assert.equal(state.writes.length,1)
    assert.deepEqual(state.writes[0],platform==='quark'?['timed',panel.targets,pass,7,{access:'private',title:panel.targets[0].name}]:
      ['link','p',panel.targets[0],change?pass:'',change])
    finish()
    await initial
    assert.equal(panel.issuedShare,state.copies[0])
    state.copyOK=true
    state.copyThrows=false
    await panel.sendShare()
    assert.equal(state.writes.length,1)
    assert.equal(state.copies.length,2)
    assert.equal(state.copies[0],state.copies[1])
    assert.equal(panel.sheetVisible,false)
    await panel.sendShare()
    assert.equal(state.copies.length,2)
    panel.finishSheet()
    assert.equal(panel.issuedShare,'')
    assert.equal(panel.mode,'')
    assert.equal(panel.text,'')
  }
})

test('a timeout closes the submission sheet without replay or a clipboard write',async()=>{
  const {panel,state}=shareSheet('quark')
  state.error='请求超时'
  await panel.sendShare()
  await panel.sendShare()
  assert.equal(panel.sheetVisible,false)
  assert.equal(state.writes.length,1)
  assert.deepEqual(state.copies,[])
})

test('expired authority, ambiguous replies and unsupported selections never share another item',async()=>{
  for(const option of ['stale','space','multiple','after','unknown']) {
    const {panel,state}=shareSheet('ctfile')
    if(option==='stale')state.valid=false
    if(option==='space')state.space=''
    if(option==='multiple')panel.targets.push(item('6'))
    if(option==='after')state.revoke=true
    if(option==='unknown')state.error='城通分享结果未确认，请到官网核对，勿重复提交'
    await panel.sendShare()
    await panel.sendShare()
    assert.equal(state.writes.length,['after','unknown'].includes(option)?1:0)
    assert.equal(state.copies.length,0)
    assert.equal(panel.issuedShare,'')
    if(option==='unknown')assert.deepEqual(state.messages,[state.error])
  }
})
