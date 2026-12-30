// Player + real folder filtering, with independently issued synthetic leases.
// Listing a directory must never restore a second item or read its contents.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import {extension,mimeOf,filePreviewCategory} from '../entry/src/main/ets/media/MediaFormat.ts'
const read=file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const code=['core/Links.ts','cloud/FolderPlaylist.ets','media/FolderCaptions.ets','cloud/SharePlayback.ets'].map(read).join('\n')
const create=new Function('extension','mimeOf','filePreviewCategory','Options','ShareSession','ShareDownload','AccountStore',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn sharePlayback')
const always=()=>true
const account='a'
const item=(id,name)=>({id,name,folder:false,bytes:137,download:'https://expired.test/ticket',grant:'secret'})
function fixture(platform='quark'){
  const s={owner:account,actions:[],created:[],removed:[],refresh:[],live:true}
  const rows=[item('ep1','show.01.mp4'),item('ep2','show.02.mp4'),item('sub','show.02.zh.srt'),
    {...item('restricted','show.03.mp4'),restoreBlocked:true},{...item('blocked','show.04.mp4'),downloadBlocked:true},
    {...item('estimated','show.05.mp4'),exactBytes:false}]
  const source=id=>({url:'https://example.test/'+id,headers:{},bytes:137})
  const link={platform,url:'https://example.test/share',code:'synthetic-code'}
  const issue=id=>{
    s.created.push(id)
    return {owner:s.issued??account,lease:{release:()=>s.removed.push(id)},source:source(id),
      refresh:async active=>{assert.ok(active());s.refresh.push(id);return source(id+'-renewed')}}
  }
  class Session{cancel(){s.actions.push('cancel')}}
  class Route{
    constructor(link,options,session,valid){this.valid=valid;assert.equal(options.quarkFast,false)}
    close(){s.actions.push('close')}
    async select(items,path,logged){
      assert.ok(this.valid() && logged);assert.equal(items.length,1)
      assert.equal(items[0].download,'')
      assert.equal(items[0].grant,platform==='baidu'?'secret':undefined)
      if(s.wrong) return [{...items[0],id:'wrong'}]
      return items
    }
    async ticket(file,path,playback){
      assert.equal(playback,true)
      await s.hold
      return issue(file.id)
    }
  }
  const bind=create(extension,mimeOf,filePreviewCategory,class{},Session,Route,{watching:()=>()=>s.live,expired:()=>false,downloadId:()=>s.owner,ownerId:()=>s.legacy?'':s.owner})
  const bound=bind(link,[],rows,rows[0],issue('ep1'),{temporaryShares:true})
  rows[1].name='changed in page'
  return Object.assign(s,bound)
}
test('one temporary file per requested episode, existing grants for retries, sidecars independent from playback',async()=>{
  for (const platform of ['quark','uc','aliyun','xunlei','pan123','c139','pikpak','guangya','baidu']) {
    const s=fixture(platform),f=s.folder
    assert.deepEqual(f.items.map(i=>i.title),['show.01.mp4','show.02.mp4'])
    assert.equal(f.subtitles(0).length,1)
    assert.equal(f.subtitles(0)[0].automatic,undefined)
    const [sub]=f.subtitles(1)
    assert.equal(sub.automatic,undefined)
    assert.equal(sub.title,'show.02.zh.srt')
    assert.doesNotMatch(JSON.stringify(f),/secret|expired|example|synthetic|ticket/)
    assert.deepEqual(s.created,['ep1'])
    await f.episode(0).refresh(always)
    assert.deepEqual(s.refresh,['ep1'])
    assert.deepEqual(s.created,['ep1'])
    const second=await f.episode(1).refresh(always)
    assert.equal(second.url,'https://example.test/ep2')
    assert.deepEqual(s.removed,['ep1'])
    const caption=await sub.refresh(always)
    assert.deepEqual(s.created,['ep1','ep2','sub'])
    caption.release()
    await f.episode(1).refresh(always)
    assert.deepEqual(s.refresh,['ep1','ep2'])
    assert.deepEqual(s.removed,['ep1','sub'])
    s.release();s.release()
    assert.deepEqual(s.removed,['ep1','sub','ep2'])
    await assert.rejects(f.episode(0).refresh(always))
  }
})
test('cancel, close, replacement and account races never leak a late lease',async()=>{
  for(const mode of ['close','switch','cancel','replacement','owner']){
    const s=fixture()
    let proceed,stop
    s.hold=new Promise(done=>proceed=done)
    if(mode==='replacement')s.wrong=true
    if(mode==='owner')s.issued='another'
    const pending=s.folder.episode(1).refresh(always,cancel=>{stop=cancel})
    await Promise.resolve()
    if(mode==='close')s.release()
    if(mode==='switch')s.owner='changed'
    if(mode==='cancel')stop()
    proceed()
    await assert.rejects(pending)
    s.release()
    assert.deepEqual(s.removed,s.created,mode)
  }
})

test('a browser slot alone cannot authorize the next episode if the verified owner is lost',async()=>{
  const s=fixture()
  s.legacy=true
  await assert.rejects(s.folder.episode(1).refresh(always))
  assert.deepEqual(s.created,['ep1'])
  s.release()
  assert.deepEqual(s.removed,['ep1'])
})
