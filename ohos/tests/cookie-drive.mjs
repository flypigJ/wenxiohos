import {test} from 'node:test'
import assert from 'node:assert/strict'
import {stripTypeScriptTypes} from 'node:module'
import {readFileSync} from 'node:fs'

const source = ['Files.ts','CookieDrive.ets'].map(f => readFileSync(new URL('../entry/src/main/ets/cloud/'+f,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const build = new Function('webview','rcp',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn CookieDrive')
function fixture(platform,replies){
  const state={cookie:'mock',calls:[]}
  const Drive=build({WebCookieManager:{fetchCookie: async()=>state.cookie}},{
    Request:class{constructor(url,method,headers,body){Object.assign(this,{url:new URL(url),method,headers,body:new URLSearchParams(body)})}},
    createSession(opts){
      assert.equal(opts.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        state.calls.push(req)
        return {statusCode:200,toString:()=>JSON.stringify(replies.shift())}
      }}
    }
  })
  state.drive=new Drive(platform)
  return state
}
test('Baidu uses exact parent and refuses a changed identity before mutation',async()=>{
  const s=fixture('baidu',[{errno:0,list:[{path:'/a/test',server_filename:'test',isdir:0,size:5}]},{errno:0}])
  const [row]=await s.drive.list('/a')
  await s.drive.move([row],'0')
  assert.deepEqual(JSON.parse(s.calls[1].body.get('filelist')),[{path:'/a/test',dest:'/',newname:'test'}])
  s.cookie='other'
  await assert.rejects(s.drive.remove([row]),/登录/)
  assert.equal(s.calls.length,2)
  await assert.rejects(fixture('baidu',[{errno:0,list:[{path:'/outside',server_filename:'outside'}]}]).drive.list('/a'))
})
test('115 paginates using returned count, writes form fields to the pinned host',async()=>{
  const s=fixture('pan115',[{state:true,count:2,data:[{cid:'9',n:'docs'}]},
    {state:true,count:2,data:[{fid:'89',n:'old'}]},{state:true}])
  const rows=await s.drive.list('0')
  assert.equal(rows[0].folder,true)
  assert.equal(s.calls[1].url.searchParams.get('offset'),'1')
  await s.drive.writeName('0','new',rows[1])
  assert.equal(s.calls[2].body.get('files_new_name[89]'),'new')
  assert.ok(s.calls.every(c=>c.url.host==='webapi.115.com'))
})

test('115 saves selected files together and confirms password and expiry before copying a link',async()=>{
  const rows=[{id:'4'},{id:'9'}]
  const state=fixture('pan115',[{state:true},{state:true,data:{share_code:'test'}},{state:true}])
  await state.drive.receive(rows,'abc','Q2w3')
  assert.equal(state.calls[0].body.get('file_id'),'4,9')
  assert.equal(state.calls[0].body.get('cid'),'0')
  assert.equal(await state.drive.share(rows,'K1c4',7),'https://115cdn.com/s/test 提取码：K1c4')
  assert.equal(state.calls[2].body.get('receive_code'),'K1c4')
  assert.equal(state.calls[2].body.get('share_duration'),'7')
  const partial=fixture('pan115',[{state:true,data:{share_code:'abc'}},{state:false}])
  await assert.rejects(partial.drive.share(rows,'Ab12',1),/已创建/)
  assert.equal(partial.calls.length,2)
})
test('Batch actions keep the full list and the destination for 115 and Baidu',async()=>{
  const rows=[{id:'3',name:'photos',folder:true},{id:'9',name:'a.png'}]
  const pan=fixture('pan115',[{state:true},{state:true},{state:true}])
  await pan.drive.move(rows,'12')
  await pan.drive.remove(rows)
  await pan.drive.receive(rows,'abc','A123','13')
  assert.deepEqual(Object.fromEntries(pan.calls[0].body),{'fid[0]':'3','fid[1]':'9',pid:'12'})
  assert.equal(pan.calls[1].body.get('fid[1]'),'9')
  assert.equal(pan.calls[2].body.get('cid'),'13')
  const baidu=fixture('baidu',[{errno:0},{errno:0}])
  const paths=rows.map(f=>({...f,id:'/source/'+f.name}))
  await baidu.drive.move(paths,'/target')
  await baidu.drive.remove(paths)
  assert.deepEqual(JSON.parse(baidu.calls[0].body.get('filelist')),paths.map(f=>({path:f.id,newname:f.name,dest:'/target'})))
  assert.deepEqual(JSON.parse(baidu.calls[1].body.get('filelist')),paths.map(f=>f.id))
})
