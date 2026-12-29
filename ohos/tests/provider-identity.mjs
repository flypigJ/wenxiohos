// A label, a device or a web login hint is not proof of account ownership.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {driveFixture,loadDrive} from './support/drive.mjs'

const {DriveV1,Guangya,Pan123,Tianyi,RecordDisk,Weiyun,Aliyun,Mobile}=loadDrive(
  ['drives/Session.ets','drives/DriveV1.ts','drives/Guangya.ts','drives/Pan123.ets','drives/Tianyi.ts',
    'drives/RecordDisk.ets','drives/Weiyun.ets','drives/Aliyun.ets','drives/Mobile.ets'],
  ['DriveV1','Guangya','Pan123','Tianyi','RecordDisk','Weiyun','Aliyun','Mobile'],{recordField:async()=>''})

test('each profile method uses the authenticated service ID and fixed path, ignoring display hints',async()=>{
  for (const [Type,id,response,path] of [
    [DriveV1,'pikpak',{sub:'123'},'/v1/user/me'],
    [Guangya,'guangya',{data:{user_id:123}},'/v1/user/me'],
    [Pan123,'pan123',{code:0,data:{UID:'123'}},'/b/api/user/info'],
    [Tianyi,'tianyi',{userId:123},'/api/open/user/getUserInfoForPortal.action']
  ]){
    const {drive,calls}=driveFixture(Type,id,[response,{code:0,data:{Nickname:'123'},loginName:'123'}])
    assert.equal(await drive.identify(),'123')
    assert.equal(calls[0].method,'GET')
    assert.equal(calls[0].url.pathname,path)
    assert.equal(await drive.identify(),'')
  }
  for(const [Type,id] of [[DriveV1,'xunlei'],[Mobile,'c139']]){
    const {drive,calls}=driveFixture(Type,id,[],{subject:'unverified',access:'ud_id=987'})
    assert.equal(await drive.identify(),'')
    assert.equal(calls.length,0)
  }
})

test('RecordDisk rejects inconsistent account profiles; Weiyun and Aliyun reuse checked metadata from the root',async()=>{
  const record=userId=>({code:200,map:{userId}})
  for(const id of ['ilanzou','feijipan']){
    const {drive,calls}=driveFixture(RecordDisk,id,[record(145),record('145')])
    assert.equal(await drive.identify(),'145')
    assert.equal(await drive.identify(),'145')
    assert.equal(calls.length,id==='ilanzou'?1:2)
  }
  await assert.rejects(driveFixture(RecordDisk,'feijipan',[record('12'),record('99')]).drive.identify(),/账号/)
  const reply=body=>({ret:0,data:{rsp_header:'{"retcode":0}',rsp_body:JSON.stringify({RspMsg_body:body})}})
  const weiyun=driveFixture(Weiyun,'weiyun',[reply({uin:'192',main_dir_key:'r'}),reply({finish_flag:true}),
    reply({uin:'193',main_dir_key:'r'})],{cookie:true,access:'weiyun_qq_openid=synthetic'})
  await weiyun.drive.list('0')
  assert.equal(await weiyun.drive.identify(),'192')
  assert.equal(weiyun.calls.length,2)
  await assert.rejects(weiyun.drive.capacity(),/账号/)
  const ali=driveFixture(Aliyun,'aliyun',[{user_id:'321',resource_drive_id:'1',backup_drive_id:'2'}],{subject:''})
  await ali.drive.list('0')
  assert.equal(await ali.drive.identify(),'321')
  assert.equal(ali.calls.length,1)
})

test('Wopan authenticates its profile separately and preserves the protocol field used for quota',async()=>{
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    woHeader:async(key,channel)=>({key,channel}),woEnvelope:async value=>value})
  const reply=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})
  const {drive,calls}=driveFixture(Wopan,'wopan',[reply({userId:'verified'}),reply({usageInfo:{byteUsedSize:3,byteTotalSize:7}})],
    {quotaUser:'protocol-user',subject:'verified'})
  assert.equal(await drive.identify(),'verified')
  assert.equal(calls[0].path,'/api-user/dispatcher')
  assert.deepEqual(calls[0].payload.header,{key:'AppQueryUser',channel:'api-user'})
  assert.equal(calls[0].payload.body.clientId,'1001000035')
  assert.equal(JSON.parse(calls[0].payload.body.param).accessToken,'sample')
  assert.deepEqual(await drive.capacity(),{used:3,total:7})
  assert.equal(calls[1].path,'/wohome/dispatcher')
  assert.equal(JSON.parse(calls[1].payload.body.param).phoneNum,'protocol-user')
})

const expired=/登录已过期/
const otherFailure=error=>error instanceof Error && !expired.test(error.message)

test('HTTP-200 expiry is provider-specific; verification, permissions and quota failures stay recoverable',async()=>{
  for(const [platform,failures] of [
    ['pikpak',[{error_code:4126},{error_code:'4126'},{error:'unauthenticated'},
      {error:'invalid_grant'},{error:'invalid_refresh_token'}]],
    ['xunlei',[{error:'unauthenticated'}]]
  ]){
    for(const response of failures){
      const {drive,calls}=driveFixture(DriveV1,platform,[response])
      await assert.rejects(drive.capacity(),expired)
      assert.equal(calls.length,1)
    }
    for(const error of ['captcha_required','captcha_invalid','captcha_token_invalid','invalid_password',
      'space_not_enough','storage_space_not_enough','permission_denied']){
      const {drive}=driveFixture(DriveV1,platform,[{error},{error,error_code:4126}])
      await assert.rejects(drive.capacity(),otherFailure)
      await assert.rejects(drive.list('0'),otherFailure)
    }
  }
  for(const response of [{error_code:4126},{error:'invalid_refresh_token'},{error:'invalid_grant'}]){
    await assert.rejects(driveFixture(DriveV1,'xunlei',[response]).drive.capacity(),otherFailure)
  }
  for(const platform of ['ilanzou','feijipan']){
    for(const code of [-2,'-2',-1,'-1',403,409,429,503,[-2]]) {
      const {drive}=driveFixture(RecordDisk,platform,[{code}])
      const login=!Array.isArray(code) && (Number(code)===-2 || (platform==='ilanzou'&&Number(code)===-1))
      await assert.rejects(drive.identify(),login?expired:otherFailure)
    }
  }
})

const woProfile=()=>loadDrive(['drives/Wopan.ets'],['Wopan'],{
  woHeader:async(key,channel)=>({key,channel}),woEnvelope:async value=>value}).Wopan
const woReply=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})

test('a legacy Wopan record without a verified subject uses the authenticated profile for quota',async()=>{
  const Wopan=woProfile()
  for(const quotaUser of [undefined,'browser-hint']){
    const {drive,calls,login}=driveFixture(Wopan,'wopan',[
      woReply({userId:'official-123'}),woReply({usageInfo:{byteUsedSize:7,byteTotalSize:18}})
    ],{subject:'',quotaUser})
    assert.deepEqual(await drive.capacity(),{used:7,total:18})
    assert.deepEqual(calls.map(c=>c.payload.header.key),['AppQueryUser','QueryCloudUsageInfo'])
    assert.equal(JSON.parse(calls[1].payload.body.param).phoneNum,'official-123')
    assert.equal(login.subject,'')
  }
  for(const profile of [{phoneNum:'untrusted'},{userId:'guest'},{userId:'0'},{userId:'bad\nid'},{userId:['123']}]){
    const {drive,calls}=driveFixture(Wopan,'wopan',[woReply(profile)],{subject:'',quotaUser:'hint'})
    assert.equal(await drive.capacity(),undefined)
    assert.equal(calls.length,1)
  }
})

test('Wopan requires a rejected receipt and an explicit login failure, not generic authorization errors',async()=>{
  const Wopan=woProfile()
  for(const [desc,isExpired] of [['登录已失效，请重新登录',true],['accessToken已过期',true],['invalid access token',true],
    ['验证码 token 已过期',false],['登录验证失败',false],['没有权限',false],['鉴权失败',false],['容量不足',false],['系统繁忙',false]]){
    const response={STATUS:'200',RSP:{RSP_CODE:'9000',RSP_DESC:desc}}
    const {drive,calls}=driveFixture(Wopan,'wopan',[response],{subject:''})
    await assert.rejects(drive.capacity(),isExpired?expired:otherFailure)
    assert.equal(calls.length,1)
  }
})
