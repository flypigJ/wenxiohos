// Provider contract fixtures for the personal upload API only.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {loadDrive} from './support/drive.mjs'

function fixture(opts={}) {
  const bytes=Buffer.alloc(250001,4)
  const digest=createHash('sha256').update(bytes).digest('hex')
  const auth='Basic personal-owner-only'
  const login={cookie:true,platform:'c139',access:'authorization='+auth,device:'',subject:'user'}
  const s={ok:true,files:[],parts:0,merges:0,addresses:[]}
  const stat={ino:1n,mtime:123,mtimeNs:123n,ctimeNs:123n,location:1,size:bytes.length,isFile:()=>true}
  const hash={createHash:name=>{
    const value=createHash(name)
    return {update:buf=>value.update(Buffer.from(buf)),digest:()=>value.digest('hex')}
  }}
  const crypto={createMd:name=>{
    const value=createHash(name)
    return {update:async({data})=>value.update(data),digest:async()=>({data:value.digest()})}
  }}
  const fs={stat:async()=>({...stat}),read:async(fd,out,{offset,length})=>{
    new Uint8Array(out).set(bytes.subarray(offset,offset+length));return length
  }}
  const ok=data=>({statusCode:200,toString:()=>JSON.stringify({resultCode:'0',data})})
  const file={fileId:'33',type:'file',parentFileId:'root',name:'document.txt',size:bytes.length,contentHash:digest}
  const rcp={
    Request:class {constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body})}},
    createSession:({requestConfiguration:cfg})=>({
      async fetch({url,method,body,headers,destination}){
        assert.equal(cfg.transfer.autoRedirect,false)
        s.addresses.push(url)
        assert.equal(headers.Cookie,undefined)
        if(method==='PUT'){
          s.parts++
          assert.equal(headers.Authorization,undefined)
          assert.equal(url.hostname,'upload.yun.139.com')
          assert.equal(headers['Content-Length'],String(bytes.length))
          const read=[]
          for(;;) {
            const block=await body(65536)
            if(!block.byteLength)break
            read.push(Buffer.from(block))
            if(opts.switched)s.ok=false
          }
          assert.ok(Buffer.concat(read).equals(bytes))
          if(opts.disconnect)throw new Error('lost PUT')
          if(opts.storageReply)destination(new TextEncoder().encode(opts.storageReply).buffer)
          return {statusCode:opts.redirect?307:200,headers:{}}
        }
        assert.equal(url.origin,'https://personal-kd-njs.yun.139.com')
        assert.equal(method,'POST')
        assert.equal(headers.Authorization,auth)
        const payload=JSON.parse(body)
        switch(url.pathname) {
          case '/hcy/file/list':
            assert.equal(payload.parentFileId,'root')
            return ok({items:s.files})
          case '/hcy/file/create':
            assert.equal(payload.parentFileId,'root')
            if(payload.type==='folder'){
              const dir={fileId:'99',type:'folder',name:payload.name,parentFileId:'root'}
              s.files.push(dir)
              return ok(dir)
            }
            assert.equal(payload.contentHash,digest)
            assert.equal(payload.fileRenameMode,'auto_rename')
            assert.deepEqual(payload.partInfos,[{partNumber:1,partSize:bytes.length,parallelHashCtx:{partOffset:0}}])
            if(opts.reuse){
              s.files.push(file)
              return ok({...file,rapidUpload:true})
            }
            return ok({...file,uploadId:'job',partInfos:[{partNumber:opts.index??1,
              uploadUrl:opts.url??'https://upload.yun.139.com/path?ticket=node&partNumber=1&uploadId=job'}]})
          case '/hcy/file/complete':
            s.merges++
            assert.equal(payload.fileId,file.fileId)
            assert.equal(payload.uploadId,'job')
            assert.equal(payload.contentHash,digest)
            s.files.push(file)
            return ok({...file,success:!opts.failure,contentHash:opts.mismatch?'wrong':digest})
          default: throw new Error('unexpected request')
        }
      },close(){},cancel(){}
    })
  }
  const AccountStore={active:()=>s.ok?login:undefined,valid:key=>s.ok&&key===login,confirm:async key=>s.ok&&key===login}
  const api=loadDrive(['drives/Transport.ets','drives/Mobile.ets',...['UploadFile','UploadGrant','UploadSession','TokenUpload',
    'PersonalUpload'].map(v=>'uploads/'+v+'.ets')],['UploadFile','UploadSession','sendFile','mobileParts','validParent'],
    {rcp,fs,hash,AccountStore,crypto,cookieValue:(_,name)=>name==='authorization'?auth:'',mimeOf:()=>'',extension:()=>''})
  const session=new api.UploadSession('c139','0',login.access,()=>s.ok)
  const local=new api.UploadFile({fd:1,name:file.name},stat,()=>session.check(),()=>{})
  s.run=()=>api.sendFile(session,local,login.access)
  s.session=session
  s.api=api
  return s
}

test('mobile uploads to the selected personal directory via a scoped URL without sending the account authorization',async()=>{
  const s=fixture()
  assert.equal(await s.run(),'33')
  assert.equal(s.parts,1)
  assert.equal(s.merges,1)
  const folder=fixture()
  assert.equal((await folder.session.directory('new','')).id,'99')
  const rapid=fixture({reuse:true})
  assert.equal(await rapid.run(),'33')
  assert.equal(rapid.parts,0)
  assert.equal(rapid.merges,0)
})

test('mobile rejects family IDs, stale sessions, mismatched grants and storage redirects before merging',async()=>{
  for(const opts of [{index:2},{url:'https://upload.yun.139.com.evil.invalid/path?token=node'},
    {url:'https://upload.yun.139.com/path?token=personal-owner-only'},{switched:true},{redirect:true},{disconnect:true},
    {url:'https://personal-kd-njs.yun.139.com/hcy/file/complete?ticket=node'},
    {storageReply:'{"resultCode":"4400"}'},{storageReply:'{"success":false}'},{storageReply:'<e:Error/>'}]) {
    const s=fixture(opts)
    assert.equal(s.api.validParent('c139','@c139:private:d:1'),false)
    await assert.rejects(s.session.mobile.beginUpload('@c139:home','guest',0,'',[]),/只读|浏览/)
    assert.equal(s.addresses.length,0)
    await assert.rejects(s.run(),/network|account|reply|host|refused/)
    assert.equal(s.merges,0)
  }
  const mismatch=fixture({mismatch:true})
  await assert.rejects(mismatch.run(),/receipt/)
  assert.equal(mismatch.session.submitted,true)
  assert.equal(mismatch.merges,1)
  const negative=fixture({failure:true})
  await assert.rejects(negative.run(),/refused/)
  assert.equal(negative.session.submitted,true)
  assert.equal(negative.merges,1)
})

test('mobile batches 100 descriptors with exact offsets for very large files, without allocating the payload',()=>{
  const {api}=fixture()
  const size=512*1024*1024
  const file={size:103*size+7}
  const first=api.mobileParts(file,size,0,104)
  const rest=api.mobileParts(file,size,100,104)
  assert.equal(first.length,100)
  assert.equal(rest.length,4)
  assert.deepEqual(rest.at(-1),{partNumber:104,partSize:7,parallelHashCtx:{partOffset:103*size}})
})
