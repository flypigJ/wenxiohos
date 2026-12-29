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
