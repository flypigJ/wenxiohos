// Offline login refusals use the actual control transport and upload adapter.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

function fixture(platform, responses) {
  const calls = []
  const rcp = {
    Request: class {
      constructor(url, method) { this.path = new URL(url).pathname; this.method = method }
    },
    createSession: () => ({
      close() {},
      async fetch(req) {
        calls.push(req.path)
        const [statusCode, data] = responses.shift()
        return {statusCode, toString: () => typeof data === 'string' ? data : JSON.stringify(data)}
      }
    })
  }
  const login = {platform, access:'synthetic-only', device:'local', client:'web', cookie:false}
  const AccountStore = {confirm:async value => value === login, valid:value => value === login}
  const {DriveUpload, DriveTransport} = loadDrive(['drives/Transport.ets', 'drives/DriveV1.ts',
    'drives/Guangya.ts', 'uploads/UploadFile.ets', 'uploads/DriveUpload.ets'], ['DriveUpload','DriveTransport'],
    {rcp, AccountStore})
  const adapter = new DriveUpload(login,'0', () => assert.fail('unexpected storage request'))
  const state = {submitted:false, check(){}, async checkAccount(){}, async vacant(){}}
  const file = {name:'sample', size:32, async gcid(){return 'TEST'}, async hashes(){return {md5:'digest'}}, confirming(){}}
  return {calls, state, rapid:()=>adapter.rapid({...file,md5:'a'.repeat(32)},state), upload:() => adapter.upload(file,state), folder:() => adapter.folder('folder'),
    ordinary:() => new DriveTransport(login).send({method:'POST', path:'/drive/v1/files', headers:{}, body:'{}'})}
}

for (const platform of ['pikpak','xunlei','guangya']) {
  test(platform + ' only releases an unambiguous rejection at the initial create', async () => {
    for (const response of [[401,''], [401,{error:'unauthenticated'}], [200,{code:401, success:false}],
      [200,{error:'unauthenticated', message:'expired', data:null}]]) {
      const s = fixture(platform,[response])
      await assert.rejects(s.upload(), {message:'login'})
      assert.equal(s.state.submitted,false)
      assert.equal(s.calls.length,1)
    }
    const folder = fixture(platform,[[401,'']])
    await assert.rejects(folder.folder(), {message:'upload-login'})
    const ordinary = fixture(platform,[[401,'']])
    await assert.rejects(ordinary.ordinary(), /登录已过期/)
  })

  test(platform + ' does not replay partial, contradictory or post-commit login failures', async () => {
    for (const response of [[401,'<bad>'], [401,{file:{id:'server-id'}}], [401,{code:0}], [401,{code:[401]}],
      [200,{code:401, data:{taskId:'created'}}], [200,{code:401, success:true}],
      [200,{error:'unauthenticated', file:{id:'created'}}],
      [200,{error:'captcha_required', resumable:{params:{key:'stub'}}}]]) {
      const s = fixture(platform,[response])
      await assert.rejects(s.upload())
      assert.equal(s.state.submitted,true,JSON.stringify(response))
      assert.equal(s.calls.length,1)
    }
    const created = platform === 'guangya' ? {code:156,data:{taskId:'task'}} :
      {file:{id:'created',phase:'PHASE_TYPE_COMPLETE',size:'32',name:'sample'}}
    const late = fixture(platform,[[200,created],[401,'']])
    await assert.rejects(late.upload())
    assert.equal(late.state.submitted,true)
    assert.equal(late.calls.length,2)
  })
}

test('Drive v1 distinguishes a rejected verification challenge from a created file', async () => {
  for (const platform of ['pikpak','xunlei']) {
    const s = fixture(platform,[[200,{error:'captcha_required',error_code:9}]])
    await assert.rejects(s.upload(), {message:'verification'})
    assert.equal(s.state.submitted,false)
  }
})

test('PikPak login expiry does not unlock another service or an ambiguous grant',async()=>{
  for (const denial of [{error_code:4126},{error:'invalid_grant'},{error:'invalid_refresh_token'}]) {
    const s=fixture('pikpak',[[200,denial]])
    await assert.rejects(s.upload(),{message:'login'})
    assert.equal(s.state.submitted,false)
    const other=fixture('xunlei',[[200,denial]])
    await assert.rejects(other.upload())
    assert.equal(other.state.submitted,true)
    const mixed=fixture('pikpak',[[200,{...denial,task:{id:'maybe'}}]])
    await assert.rejects(mixed.upload())
    assert.equal(mixed.state.submitted,true)
  }
})

test('Guangya rapid unlocks a definite initial login refusal only, never a partial receipt or a failed poll', async()=>{
  for(const response of [[401,''], [401,{error:'unauthenticated'}], [200,{code:401, success:false}]]){
    const s=fixture('guangya',[response])
    await assert.rejects(s.rapid(),{message:'login'})
    assert.equal(s.state.submitted,false)
    assert.equal(s.calls.length,1)
  }
  for(const responses of [[[401,{file:{id:'server-id'}}]], [[200,{code:401,data:{taskId:'partial'}}]],
    [[200,{code:156,data:{taskId:'created'}}],[401,'']]]){
    const count=responses.length
    const s=fixture('guangya',responses)
    await assert.rejects(s.rapid())
    assert.equal(s.state.submitted,true)
    assert.equal(s.calls.length,count)
  }
})
