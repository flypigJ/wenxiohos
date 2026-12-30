import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const source=['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/Capabilities.ts','cloud/ContentLinks.ts',
  'cloud/BaiduContent.ets','cloud/shares/BaiduShare.ets','cloud/ExtraShares.ets','cloud/ShareSession.ets']
  .map(file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('rcp','accountCookie','util',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {ShareSession,parseLinks}')
const file={id:'42',name:'demo.bin',bytes:5,folder:false,download:''}
function fixture(platform,bound=true) {
  const state={live:true,calls:[],lookups:[]}
  const binding={platform,ownerId:'B',valid:()=>state.live}
  const cookies=account=>platform==='baidu'?'BDUSS='+account:'__pus='+account+'; __puus=fixture'
  const cookie=async(_url,_pinned,target)=>{
    if(target) {
      assert.equal(target,binding)
      if(!target.valid())throw Error('invalid')
    }
    state.lookups.push(target?'B':'A')
    return cookies(target?'B':'A')
  }
  const rcp={Request:class{constructor(url,method,headers){this.url=url;this.headers=headers}},
    createSession:()=>({close(){},cancel(){},async fetch(req){
      state.calls.push(req.headers.Cookie)
      state.onRead?.()
      const row=platform==='baidu'?{errno:0,uk:'77',share_id:'88',list:[{fs_id:42,server_filename:file.name,
        isdir:0,size:5,path:'/demo.bin'}]}:req.url.includes('sharepage/token')?{data:{stoken:'ticket'}}:
        {data:{list:[{fid:'42',file_name:file.name,dir:0,size:5,share_fid_token:'fresh'}]}}
      const body=JSON.stringify(row)
      req.destination?.(new TextEncoder().encode(body).buffer)
      return {statusCode:200,toString:()=>body}
    }})}
  const {ShareSession,parseLinks}=load(rcp,cookie,{generateRandomUUID:()=>'sample',
    TextDecoder:{create:()=>({decodeToString:v=>new TextDecoder().decode(v)})}})
  const host={quark:'pan.quark.cn',uc:'drive.uc.cn',baidu:'pan.baidu.com'}[platform]
  state.make=target=>new ShareSession(parseLinks('https://'+host+'/s/1sample')[0],target)
  state.session=state.make(bound?binding:undefined)
  state.run=(temporary=false)=>state.session.prepareRestore([file],[],()=>true,temporary)
  state.expected=cookies(bound?'B':'A')
  return state
}
for(const platform of ['quark','uc','baidu']) {
  test(platform+' uses the explicitly selected account for every share-page check and preserves ordinary saves',async()=>{
    for(const bound of [true,false]){
      const s=fixture(platform,bound)
      const result=await s.run()
      assert.equal(result.items[0].id,file.id)
      assert.ok(s.lookups.length>1)
      assert.ok(s.lookups.every(id=>id===(bound?'B':'A')))
      assert.ok(s.calls.length)
      assert.ok(s.calls.every(raw=>raw.includes(s.expected)))
    }
  })
  test(platform+' rejects an invalidated handle and will not reuse a manual-save binding to download',async()=>{
    const stale=fixture(platform)
    stale.live=false
    await assert.rejects(stale.run())
    assert.equal(stale.calls.length,0)
    const changed=fixture(platform)
    changed.onRead=()=>{changed.live=false}
    await assert.rejects(changed.run())
    assert.equal(changed.calls.length,1)
    const fresh=fixture(platform)
    await assert.rejects(fresh.run(true))
    await assert.rejects(fresh.session.prepareDownload('',[file],false))
    assert.equal(fresh.calls.length,0)
  })
}
