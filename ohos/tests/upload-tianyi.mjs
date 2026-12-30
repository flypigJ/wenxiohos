import {test} from 'node:test'
import assert from 'node:assert/strict'
import {constants,createHash,createHmac,createCipheriv,generateKeyPairSync,publicEncrypt,randomBytes} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

const part=10*1024*1024
const md5=bytes=>createHash('md5').update(bytes).digest('hex')
const pub=generateKeyPairSync('rsa',{modulusLength:2048}).publicKey
const der=pub.export({format:'der',type:'spki'})
const hash={createHash:name=>{
  const h=createHash(name)
  return {update:b=>h.update(new Uint8Array(b)),digest:()=>h.digest('hex')}
}}

function fixture(o={}) {
  const content=Buffer.alloc(o.size??29,65)
  content[content.length-1]=66
  const name='A + 测试.txt'
  const entry={name,size:content.length,id:'123456789012345678'}
  const login={access:'fixture=web',platform:'tianyi',cookie:true,subject:'person',device:'local',client:'web'}
  const s={active:true,stat:{size:content.length,location:1,isFile:()=>true,mtime:1,mtimeNs:1n,ctimeNs:1n,ino:1n},
    files:o.exists?[entry]:[],folders:[],requests:[],parts:[],auth:[],commits:0,progress:[],ids:new Set()}
  const fs={
    stat:async()=>({...s.stat}),
    read:async(_fd,bytes,{offset,length})=>{
      new Uint8Array(bytes).set(content.subarray(offset,offset+length))
      return length
    }
  }
  // A grant can be in flight beside another grant. Match each envelope to
  // its original request instead of relying on a shared "last operation".
  const parameters=new Map(), envelopes=new Map()
  const cryptoFramework={
    CryptoMode:{ENCRYPT_MODE:'encrypt'},
    createRandom:()=>({generateRandomSync:n=>({data:randomBytes(n)})}),
    createAsyKeyGenerator:algo=>({
      async convertKey({data},priv){assert.equal(algo,'RSA2048');assert.equal(priv,null)
        assert.ok(der.equals(data));return {pubKey:pub}}
    }),
    createSymKeyGenerator:()=>({convertKey:async({data})=>Buffer.from(data)}),
    createMac:algo=>{
      let mac
      return {init:async key=>{mac=createHmac(algo,key)},update:async({data})=>mac.update(data),
        doFinal:async()=>({data:mac.digest()})}
    },
    createCipher:algo=>{
      let key
      return {async init(mode,k){assert.equal(mode,'encrypt');key=k},async doFinal({data}){
        if(algo==='AES128|ECB|PKCS7'){
          const aes=createCipheriv('aes-128-ecb',key,null)
          const encrypted=Buffer.concat([aes.update(data),aes.final()])
          parameters.set(encrypted.toString('hex'),Buffer.from(data).toString())
          return {data:encrypted}
        }
        assert.equal(algo,'RSA2048|PKCS1')
        const envelope=publicEncrypt({key,padding:constants.RSA_PKCS1_PADDING},data)
        envelopes.set(envelope.toString('base64'),Buffer.from(data).toString())
        return {data:envelope}
      }}
    }
  }
  class DriveTransport{
    async send({path,body}){
      if(path.startsWith('/api/open/file/listFiles.action?')){
        assert.equal(new URL('https://cloud.189.cn'+path).searchParams.get('folderId'),'-11')
        return {fileListAO:{fileList:s.files,folderList:s.folders,count:s.files.length+s.folders.length}}
      }
      if(path.startsWith('/api/open/file/createFolder.action?')){
        const fields=new URLSearchParams(body)
        assert.equal(fields.get('parentFolderId'),'-11')
        const folder={id:'135',name:fields.get('folderName')}
        s.folders.push(folder)
        return {...folder,parentFolderId:o.wrongFolder?'12':'-11'}
      }
      s.auth.push(path.split('?')[0])
      if(path.startsWith('/api/portal/v2/getUserBriefInfo.action?'))return {sessionKey:o.badSession?'':'session-test'}
      if(path.startsWith('/api/security/generateRsaKey.action?'))return {pubKey:o.badKey?'invalid':der.toString('base64'),pkId:'test'}
      throw new Error('unexpected API')
    }
    close(){}
  }
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url,method,headers,body})}},
    createSession:cfg=>({
      async fetch(req){
        const {method,url,headers,body}=req
        const route=new URL(url)
        s.requests.push({method,route,headers,cfg})
        const answer=(data,statusCode=200)=>{
          if(data)req.destination(new TextEncoder().encode(typeof data==='string'?data:JSON.stringify(data)).buffer)
          return {statusCode,headers:{}}
        }
        if(method==='PUT'){
          s.parts.push(Buffer.from(body))
          if(o.temporary && s.parts.length===1)return answer('',o.temporary)
          if(o.late)s.files.push(entry)
          if(o.switch)s.active=false
          return answer(o.partReply,o.redirect?307:200)
        }
        const now=headers['X-Request-Date']
        const encrypted=route.searchParams.get('params')
        const raw=parameters.get(encrypted), secret=envelopes.get(headers.EncryptionText)
        const aes=createCipheriv('aes-128-ecb',Buffer.from(secret.slice(0,16)),null)
        const expected=Buffer.concat([aes.update(raw),aes.final()]).toString('hex')
        const mac=createHmac('sha1',secret).update('SessionKey=session-test&Operate=GET&RequestURI='+
          route.pathname+'&Date='+now+'&params='+expected).digest('hex')
        if(expected!==encrypted || mac!==headers.Signature ||
          headers.SessionKey!=='session-test'||headers.PkId!=='test'||!now||!headers['X-Request-ID']||s.ids.has(headers['X-Request-ID'])){
          return answer({code:'invalid'})
        }
        s.ids.add(headers['X-Request-ID'])
        if(route.pathname==='/person/initMultiUpload'){
          s.init=new URLSearchParams(raw)
          return answer({code:'SUCCESS',data:{uploadFileId:'job',fileDataExists:o.instant?1:0,...o.init}})
        }
        if(route.pathname==='/person/getMultiUploadUrls'){
          const numero=Number(/^partInfo=(\d+)-/.exec(raw)?.[1])
          const checksum=createHash('md5').update(content.subarray((numero-1)*part,numero*part)).digest('base64')
          if(raw!=='partInfo='+numero+'-'+checksum+'&uploadFileId=job')return answer({code:'invalid'})
          return answer({code:'SUCCESS',uploadUrls:{['partNumber_'+numero]:{
            requestURL:o.url??'https://payload.cloud.189.cn/part/'+numero+(o.retarget && s.parts.length?'/other':'')+'?grant=part-only',
            requestHeader:o.header??encodeURIComponent('Content-MD5='+checksum)
          }}})
        }
        if(route.pathname==='/person/commitMultiUploadFile'){
          s.commits++
          s.commit=new URLSearchParams(raw)
          if(o.lost)throw new Error('connection closed')
          if(!o.absent)s.files.push(entry)
          const data={fileId:entry.id,fileSize:entry.size,fileName:name,parentFolderId:'-11',...o.receipt}
          return answer(JSON.stringify({code:'SUCCESS',data}).replace('"'+entry.id+'"',entry.id))
        }
        return answer({code:'unexpected'})
      },cancel(){},close(){}
    })
  }
  const api=loadDrive(['drives/Tianyi.ts','uploads/UploadFile.ets','uploads/TianyiUpload.ets',
    'uploads/UploadSession.ets','uploads/PersonalUpload.ets'],['UploadSession','UploadFile','sendFile'],{
    hash,cryptoFramework,rcp,fs,DriveTransport,AccountStore:{active:()=>s.active?login:undefined,valid:l=>s.active&&l===login},
    mimeOf:()=>'text/plain',extension:()=>'.txt',deviceInfo:{sdkApiVersion:26}
  })
  s.session=new api.UploadSession('tianyi',o.parent??'0',login.access,()=>s.active)
  const file=new api.UploadFile({fd:1,name},{...s.stat},()=>s.session.check(),v=>s.progress.push(v.done))
  s.run=()=>api.sendFile(s.session,file,login.access)
  s.content=content
  return s
}

test('Tianyi sends the exact slices with separate web, control and temporary part authorization',async()=>{
  const s=fixture({size:part+3})
  assert.equal(await s.run(),'123456789012345678')
  assert.deepEqual(s.auth,['/api/portal/v2/getUserBriefInfo.action','/api/security/generateRsaKey.action'])
  assert.equal(s.init.get('parentFolderId'),'-11')
  assert.equal(s.init.get('fileName'),'A + 测试.txt')
  assert.deepEqual(s.parts.map(p=>p.length),[part,3])
  assert.ok(Buffer.concat(s.parts).equals(s.content))
  const slice=md5(s.parts.map(bytes=>md5(bytes).toUpperCase()).join('\n'))
  for(const data of [s.init,s.commit]){
    assert.equal(data.get('fileMd5'),md5(s.content))
    assert.equal(data.get('sliceMd5'),slice)
  }
  assert.equal(s.commit.get('opertype'),'3')
  assert.equal(s.ids.size,4)
  for(const {method,headers,route,cfg} of s.requests){
    assert.equal(cfg.requestConfiguration.transfer.autoRedirect,false)
    assert.ok(!Object.keys(headers).some(k=>k.toLowerCase()==='cookie'))
    if(method==='PUT'){
      assert.deepEqual(Object.keys(headers),['Content-MD5'])
      assert.equal(route.hostname,'payload.cloud.189.cn')
    }else assert.equal(route.hostname,'upload.cloud.189.cn')
  }
})

test('Tianyi rechecks the listing after instant completion and checks personal folder creation',async()=>{
  const s=fixture({instant:true})
  assert.equal(await s.run(),'123456789012345678')
  assert.equal(s.commits,1)
  assert.equal(s.parts.length,0)
  assert.equal(s.init.get('sliceMd5'),md5(s.content))
  assert.equal((await fixture().session.directory('photos','')).id,'135')
  await assert.rejects(fixture({wrongFolder:true}).session.directory('photos',''))
  assert.throws(()=>fixture({parent:'@family:1'}))
  assert.throws(()=>fixture({parent:'-12'}))
})

test('Tianyi rejects cross-domain URLs, invalid grants and unexpected credentials before sending bytes',async()=>{
  for(const options of [{badSession:true},{badKey:true},{init:{fileDataExists:3}},{init:{uploadFileId:'a&b'}},
    {url:'http://upload.cloud.189.cn/f'},{url:'https://upload.cloud.189.cn.fake.test/f'},
    {url:'https://user@upload.cloud.189.cn/f'},{url:'https://upload.cloud.189.cn/f?sessionKey=abc'},
    {header:'Host=unexpected'},{header:'Cookie=abc'},{header:'Content-MD5=wrong'},
    {header:encodeURIComponent('Date=day\r\nCookie: secret')}]){
    const s=fixture(options)
    await assert.rejects(s.run())
    assert.equal(s.parts.length,0)
    assert.equal(s.commits,0)
    assert.equal(s.session.submitted,false)
  }
})

test('Tianyi renews only a failed part and rejects authorization changes or a different retry target',async()=>{
  for(const options of [{temporary:503},{temporary:503,retarget:true},{temporary:403}]){
    const s=fixture(options)
    const ok=options.temporary===503&&!options.retarget
    if(ok)assert.equal(await s.run(),'123456789012345678')
    else await assert.rejects(s.run())
    assert.equal(s.requests.filter(item=>item.route.pathname.endsWith('/initMultiUpload')).length,1)
    assert.equal(s.requests.filter(item=>item.route.pathname.endsWith('/getMultiUploadUrls')).length,options.temporary===403?1:2)
    assert.equal(s.parts.length,ok?2:1)
    if(ok)assert.deepEqual(s.parts[0],s.parts[1])
    assert.equal(s.commits,Number(ok))
  }
})

test('Tianyi cancels a commit when a part fails, an account changes or a destination appears',async()=>{
  for(const options of [{exists:true},{late:true},{switch:true},{redirect:true},{partReply:{success:false}},
    {partReply:'<Error>denied</Error>'}]){
    const s=fixture(options)
    await assert.rejects(s.run())
    assert.equal(s.commits,0)
    assert.equal(s.session.submitted,false)
  }
})

test('Tianyi commit is never replayed on ambiguity and rejects conflicting or missing listings',async()=>{
  for(const options of [{absent:true},{lost:true},{receipt:{fileId:'different'}},{receipt:{parentFolderId:'12'}},
    {receipt:{success:false}},{receipt:{fileSize:0}}]){
    const s=fixture(options)
    await assert.rejects(s.run())
    assert.equal(s.commits,1)
    assert.equal(s.session.submitted,true)
  }
})
