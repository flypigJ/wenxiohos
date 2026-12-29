import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, createHmac } from 'node:crypto'
import { driveFixture, loadDrive } from './support/drive.mjs'

const md5 = value => createHash('md5').update(value).digest('hex')
const source = {name:'sample + 天翼.bin',size:3,md5:md5('abc')}
const grant = 'https://upload.cloud.189.cn/commitFile.action'
const client = '?clientType=TELEPC&version=6.2&channelId=web_cloud.189.cn'
const hash = {createHash:name=>{
  const h=createHash(name)
  return {update:bytes=>h.update(Buffer.from(bytes)),digest:()=>h.digest('hex')}
}}
const cryptoFramework = {
  createSymKeyGenerator: () => ({convertKey:async({data})=>Buffer.from(data)}),
  createMac: algorithm => {
    let h
    return {init:async key=>{h=createHmac(algorithm,key)},update:async({data})=>h.update(data),
      doFinal:async()=>({data:h.digest()})}
  }
}

// Exercise the real UploadSession transport boundary, not an unrestricted
// uploader. All drive responses and transient grants below are synthetic.
function fixture(options={}) {
  const login={platform:'tianyi',cookie:true,access:'COOKIE_LOGIN_USER=fixture',subject:'owner'}
  const s={active:true,control:[],objects:[],lookups:0,ids:new Set(),posts:[],issues:[]}
  const target=options.parent??'12'
  class DriveTransport {
    async send(req) {
      const url=new URL(req.path,'https://cloud.189.cn')
      assert.equal(req.method,'GET')
      assert.equal(url.origin,'https://cloud.189.cn')
      if(url.pathname==='/api/open/file/listFiles.action') {
        s.lookups++
        assert.equal(url.searchParams.get('folderId'),target==='0'?'-11':target)
        const exists=options.occupied===s.lookups
        return {res_code:0,fileListAO:{count:exists?1:0,folderList:[],
          fileList:exists?[{id:'77',name:source.name,size:source.size}]:[]}}
      }
      s.control.push(url.pathname)
      if(url.pathname==='/api/portal/v2/getUserBriefInfo.action') return {sessionKey:'web-key',...options.brief}
      assert.equal(url.pathname,'/api/open/oauth2/getAccessTokenBySsKey.action')
      assert.equal(req.headers.AppKey,'8025431004')
      assert.equal(url.searchParams.get('sessionKey'),'web-key')
      assert.match(req.headers.Timestamp,/^\d+$/)
      assert.equal(req.headers.Signature,md5('AppKey=8025431004&Timestamp='+req.headers.Timestamp+'&sessionKey=web-key'))
      return {res_code:0,accessToken:'pc-access',...options.token}
    }
    close(){}
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    createSession:cfg=>({
      async fetch(req){
        const {method,headers,body}=req
        const url=new URL(req.url)
        s.objects.push(url.pathname)
        try {
          assert.equal(cfg.requestConfiguration.transfer.autoRedirect,false)
          assert.ok(!Object.keys(headers).some(k=>/^(cookie|authorization)$/i.test(k)))
          assert.doesNotMatch(JSON.stringify([req.url,body,headers]),/COOKIE_LOGIN_USER|web-key|pc-secret/)
          assert.ok(headers['X-Request-ID']&&!s.ids.has(headers['X-Request-ID']))
          s.ids.add(headers['X-Request-ID'])
          const result=(raw,statusCode=200)=>{
            if(raw)req.destination(new TextEncoder().encode(typeof raw==='string'?raw:JSON.stringify(raw)).buffer)
            return {statusCode,headers:{}}
          }
          if(method==='GET'){
            assert.equal(url.origin,'https://api.cloud.189.cn')
            assert.equal(url.pathname,'/getSessionForPC.action')
            assert.equal(url.searchParams.get('appId'),'8025431004')
            assert.equal(url.searchParams.get('accessToken'),'pc-access')
            assert.equal(headers.SessionKey,undefined)
            return result({res_code:0,sessionKey:'pc-key',sessionSecret:'pc-secret',...options.pc},options.pcStatus)
          }
          assert.equal(method,'POST')
          assert.equal(url.search,client)
          assert.equal(headers.SessionKey,'pc-key')
          assert.ok(headers.Date && !Number.isNaN(Date.parse(headers.Date)))
          const text='SessionKey=pc-key&Operate=POST&RequestURI='+url.pathname+'&Date='+headers.Date
          assert.equal(headers.Signature,createHmac('sha1','pc-secret').update(text).digest('hex').toUpperCase())
          const fields=Object.fromEntries(new URLSearchParams(body))
          s.posts.push(fields)
          if(url.pathname==='/createUploadFile.action'){
            assert.equal(url.origin,'https://api.cloud.189.cn')
            assert.equal(s.session.submitted,false)
            if(options.switch)s.active=false
            return result({res_code:0,uploadFileId:'task-42',fileCommitUrl:grant,fileDataExists:1,...options.create},
              options.createStatus)
          }
          assert.equal(req.url,grant+client)
          assert.equal(s.session.submitted,true)
          if(options.switchAfter)s.active=false
          if(options.lost)throw new Error('lost')
          return result(options.receipt??'<file><id>42</id></file>',options.commitStatus)
        } catch (error) {
          if(error.message!=='lost')s.issues.push(error)
          throw error
        }
      },cancel(){},close(){}
    })
  }
  const api=loadDrive(['drives/Tianyi.ts','uploads/UploadFile.ets','uploads/TianyiUpload.ets','uploads/UploadSession.ets'],
    ['UploadSession','uploadObjectRoute'],{cryptoFramework,hash,DriveTransport,rcp,
      AccountStore:{active:()=>s.active?login:undefined,valid:value=>s.active&&value===login}})
  s.session=new api.UploadSession('tianyi',target,login.access,()=>s.active)
  s.run=async(file=source)=>{
    try {return await s.session.remote.rapid(file,s.session)}
    finally {assert.deepEqual(s.issues,[])}
  }
  s.route=(method,url)=>api.uploadObjectRoute('tianyi',method,url)
  return s
}

test('Tianyi supplies only exact original checksums from a personal file listing',async()=>{
  const {Tianyi}=loadDrive(['drives/Tianyi.ts'],['Tianyi'])
  const file={name:source.name,size:source.size,md5:source.md5.toUpperCase()}
  const rows=[file,{...file,md5:'short'},{...file,md5:'',etag:source.md5},{...file,md5:[source.md5]},
    {...file,size:0},{...file,readOnly:true},{...file,md5:' '+source.md5},{...file,fileName:'other'},
    {...file,fileMd5:'a'.repeat(32)},{...file,parentFolderId:'32'},{...file,fileSize:2},{...file,familyId:'1'},{...file,downloadBlocked:true}]
  const response={fileListAO:{count:rows.length+1,folderList:[{...file,id:'143'}],
    fileList:rows.map((item,i)=>({...item,id:String(i+10)}))}}
  const {drive}=driveFixture(Tianyi,'tianyi',[response,{familyInfoResp:[{familyId:'1'}]},response],{cookie:true})
  const personal=await drive.list('0')
  assert.deepEqual(personal.filter(f=>f.md5).map(f=>[f.id,f.md5]),[['10',source.md5]])
  const family=(await drive.list('@spaces'))[1]
  assert.ok((await drive.list(family.id)).every(f=>f.readOnly && !f.md5))
})

test('Tianyi cross-drive reuse sends only signed metadata, checks the name twice and accepts the upstream XML receipt',async()=>{
  const s=fixture()
  assert.equal(await s.run(),'42')
  assert.equal(s.lookups,2)
  assert.equal(s.session.submitted,true)
  assert.deepEqual(s.objects,['/getSessionForPC.action','/createUploadFile.action','/commitFile.action'])
  assert.deepEqual(s.posts,[{parentFolderId:'12',fileName:source.name,size:'3',md5:source.md5,opertype:'3',
    flag:'1',resumePolicy:'1',isLog:'0'},{uploadFileId:'task-42',opertype:'1',resumePolicy:'1',isLog:'0'}])
  await assert.rejects(s.run())
  assert.equal(s.posts.length,2)
})

test('only an explicit no-data result is a miss and root means the personal drive root',async()=>{
  const s=fixture({parent:'0',create:{fileDataExists:'0'}})
  assert.equal(await s.run(),undefined)
  assert.equal(s.posts[0].parentFolderId,'-11')
  assert.equal(s.session.submitted,false)
  assert.equal(s.posts.length,1)
  for (const create of [{fileDataExists:undefined},{fileDataExists:2},{fileDataExists:0,fileId:'90'},
    {fileDataExists:0,errorCode:'NotEnoughSpace'},{fileDataExists:'0',success:false},{fileDataExists:0,md5:'wrong'}]){
    const refused=fixture({create})
    await assert.rejects(refused.run())
    assert.equal(refused.session.submitted,false)
    assert.equal(refused.posts.length,1)
  }
})

test('rapid transfer validates personal scope, metadata, authorization, late collisions and account changes',async()=>{
  assert.throws(()=>fixture({parent:'@family:1'}))
  for(const changed of [{name:'../a'},{size:-1},{size:0},{size:0.5},{size:Number.MAX_SAFE_INTEGER+1},
    {md5:'bad'},{md5:' '+source.md5}]) {
    const s=fixture()
    await assert.rejects(s.run({...source,...changed}))
    assert.equal(s.control.length+s.objects.length,0)
  }
  for(const options of [{occupied:1},{occupied:2},{switch:true},{pcStatus:302},{pc:{sessionKey:'a\nb'}},
    {brief:{sessionKey:''}},{token:{accessToken:'secret&cookie=x'}},{pc:{sessionSecret:''}},
    {create:{uploadFileId:''}},{create:{parentFolderId:'11'}},{create:{fileName:'different'}},
    {create:{size:5}},{createStatus:429},{create:{code:'UserDayFlowOverLimited'}}]) {
    const s=fixture(options)
    await assert.rejects(s.run())
    assert.equal(s.session.submitted,false)
    assert.ok(!s.objects.includes('/commitFile.action'))
  }
})

test('only the fixed grant issuer and commit destination are reachable without account cookies',async()=>{
  for (const target of [grant+'?next=1',grant+'#x',grant.replace('https:','http:'),
    grant.replace('.cn/','.cn.invalid/'),grant.replace('upload','other'),grant.replace('upload','name@upload'),
    grant.replace('commitFile','createUploadFile'),grant.replace('/commit','/../commit')]) {
    const s=fixture({create:{fileCommitUrl:target}})
    assert.equal(s.route('POST',target+client),false)
    await assert.rejects(s.run())
    assert.equal(s.session.submitted,false)
    assert.equal(s.posts.length,1)
  }
  const s=fixture()
  assert.ok(s.route('POST',grant+client))
  assert.ok(!s.route('GET',grant+client))
  assert.ok(!s.route('PUT',grant+client))
  assert.ok(!s.route('PUT','https://api.cloud.189.cn/createUploadFile.action'+client))
  assert.ok(!s.route('PUT','https://upload.cloud.189.cn/%63ommitFile.action'))
  assert.ok(!s.route('GET','https://api.cloud.189.cn/getSessionForPC.action?appId=8025431004&accessToken=other&next=1'))
})

test('Tianyi commit keeps exact large IDs, returns no inferred ID, and never retries uncertain receipts',async()=>{
  assert.equal(await fixture({receipt:'{"res_code":0,"fileId":9876543210987654321}'}).run(),'9876543210987654321')
  assert.equal(await fixture({receipt:'<?xml version="1.0" encoding="UTF-8"?>\n<file><id>43</id></file>'}).run(),'43')
  assert.equal(await fixture({receipt:{res_code:0}}).run(),'')
  assert.equal(await fixture({create:{fileId:'44'},receipt:{res_code:0}}).run(),'44')
  for (const options of [{lost:true},{switchAfter:true},{commitStatus:302},{receipt:''},{receipt:'<html>login</html>'},
    {receipt:'<file><id>42</id><errorCode>Denied</errorCode></file>'},{receipt:{success:false}},
    {receipt:{res_code:0,data:{success:false}}},{receipt:{res_code:0,uploadFileId:'other'}},
    {receipt:{res_code:0,fileName:'changed'}},{receipt:{res_code:0,fileSize:2}},{receipt:{res_code:0,md5:'other'}},
    {receipt:{res_code:0,fileId:'1',data:{fileId:'2'}}},{receipt:{res_code:0,parentFolderId:'root'}}]) {
    const s=fixture(options)
    await assert.rejects(s.run())
    assert.equal(s.session.submitted,true)
    await assert.rejects(s.run())
    assert.equal(s.posts.length,2)
  }
})

test('Tianyi reports a definite pre-commit quota or daily limit without attempting fallback',async()=>{
  for (const field of ['errorCode','res_code','code']) {
    for (const code of ['InsufficientStorageSpace','InsufficientSpace','NotEnoughSpace','UserDayFlowOverLimited']) {
      const s=fixture({create:{[field]:code}})
      await assert.rejects(s.run(),{message:code==='UserDayFlowOverLimited'?'flow':'quota'})
      assert.equal(s.session.submitted,false)
      assert.ok(!s.objects.includes('/commitFile.action'))
    }
  }
})
