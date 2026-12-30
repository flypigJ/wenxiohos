import test from 'node:test'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source=['Providers.ts','Links.ts','Library.ets'].map(file=>
  readFileSync(new URL('../entry/src/main/ets/core/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('fs','picker','preferences','hash','util','Secrets','$r',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {Library,parseLinks,libraryLink,colors,tabForeground}')
test('tab labels remain legible on light and dark navigation surfaces for every saved accent', () => {
  const {colors,tabForeground}=load(null,null,null,null,null,null,key=>key)
  const icons=colors.map(color=>tabForeground(color))
  assert.equal(new Set(icons).size,5)
  assert.equal(tabForeground('unknown'),icons[0])
  const luminance=hex=>hex.slice(1).match(/../g).reduce((total,channel,i)=>{
    const c=parseInt(channel,16)/255
    return total+[.2126,.7152,.0722][i]*(c<=.04045?c/12.92:((c+.055)/1.055)**2.4)
  },0)
  for (const dark of [false,true]) {
    const path='../entry/src/main/resources/'+(dark?'dark':'base')+'/element/color.json'
    const palette=JSON.parse(readFileSync(new URL(path,import.meta.url),'utf8')).color
    const surface=luminance(dark?'#303134':'#F1F3F5')
    for (const color of icons) {
      const value=palette.find(row=>'app.color.'+row.name===color)?.value
      assert.match(value,/^#[\da-f]{6}$/i)
      const symbol=luminance(value)
      const ratio=(Math.max(symbol,surface)+.05)/(Math.min(symbol,surface)+.05)
      assert.ok(ratio>=4.5, color+' contrast '+ratio)
    }
  }
})
const digest=text=>createHash('sha256').update(text).digest('hex')
const link=id=>'https://pan.quark.cn/s/'+id
const item=(id,passcode='Ab23',customName='')=>({isShareLink:true,customName,session:{
  mode:'share',sourceLink:{kind:'cloudShare',passcode,normalizedUrl:link(id)}}})
const body=entries=>({package:'com.wenxi.app',schema:1,classifiedVersion:1,categories:{favorites:{cloudFavorites:entries}}})
const backup=data=>JSON.stringify({format:'asterlink-backup-v2',sha256:digest(JSON.stringify(data)),data},null,2)
const plain=favorites=>JSON.stringify({kind:'wenxiohos.library.v1',favorites})
function setup(){
  const db=new Map(),vault=new Map()
  const state={db,vault,body:'',output:'',opened:[],fail:0}
  const store={
    getSync:(k,v)=>db.get(k)??v,hasSync:k=>db.has(k),deleteSync:k=>db.delete(k),putSync:(k,v)=>db.set(k,v),
    flushSync(){if(state.fail>0){state.fail--;throw Error('synthetic error')}},flush(){}
  }
  const secrets={
    async read(k){if(state.onRead) await state.onRead();return vault.get(k)??''},
    async put(k,v){if(state.onPut) await state.onPut();vault.set(k,v)},
    async remove(k){vault.delete(k)}
  }
  const fs={
    OpenMode:{READ_ONLY:1,WRITE_ONLY:2,CREATE:4,TRUNC:8},
    openSync(url,mode){state.opened.push([url,mode]);return {fd:mode}},closeSync(){},
    async stat(){return {size:Buffer.byteLength(state.body)}},
    async read(fd,array){assert.equal(fd,1);return Buffer.from(state.body).copy(Buffer.from(array))},
    async write(fd,array){assert.notEqual(fd,1);state.output=Buffer.from(array).toString('utf8');return array.byteLength}
  }
  class DocumentViewPicker {
    async select(){return state.cancel?[]:['source']}
    async save(){return state.cancel?[]:['new-backup']}
  }
  const picker={DocumentViewPicker,DocumentSaveOptions:class{},DocumentSelectOptions:class{}}
  const util={TextEncoder:class{encodeInto(t){return new TextEncoder().encode(t)}},
    TextDecoder:{create:()=>({decodeToString:bytes=>new TextDecoder().decode(bytes)})}}
  const hash={createHash:alg=>{const h=createHash(alg);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}}
  const {Library,parseLinks,libraryLink}=load(fs,picker,{getPreferencesSync:()=>store},hash,util,secrets)
  state.library=new Library({})
  state.entry=(id,code)=>libraryLink(parseLinks(link(id)+(code?'?pwd='+code:''))[0])
  state.read=()=>state.library.read('favorites')
  state.full=()=>state.library.favoriteCodes(state.read())
  return state
}

test('renaming preserves URL, original name, order and protected codes; empty aliases restore defaults',async()=>{
  const s=setup()
  const a=s.entry('first','P3Q4'),b=s.entry('second','F2W3')
  await s.library.favorite(a,false)
  await s.library.favorite(b,false)
  const renamed=await s.library.renameFavorite(s.read(),a,'  我的课程  ')
  assert.deepEqual(renamed.map(i=>[i.url,i.code,i.alias]),[[b.url,b.code,undefined],[a.url,a.code,'我的课程']])
  assert.equal(renamed[1].name,a.name)
  assert.equal(s.read()[1].alias,'我的课程')
  await assert.rejects(s.library.renameFavorite(renamed,a,'P3Q4'))
  await assert.rejects(s.library.renameFavorite(renamed,a,'x'.repeat(81)))
  await assert.rejects(s.library.renameFavorite(renamed,a,'abc\nprivate'))
  await s.library.favorite(s.entry('first','Z9Y6'),false)
  const fresh=await s.full()
  assert.equal(fresh[0].alias,'我的课程')
  assert.equal(fresh[0].code,'Z9Y6')
  assert.doesNotMatch(s.db.get('favorites'),/P3Q4|Z9Y6|F2W3|pwd|code/)
  const reset=await s.library.renameFavorite(fresh,a,' ')
  assert.equal(reset[0].alias,undefined)
  await s.library.favorite(a,true)
  await assert.rejects(s.library.renameFavorite(fresh,a,'stale'))
  assert.deepEqual((await s.full()).map(row=>row.url),[b.url])
  assert.throws(()=>s.library.persist('favorites',[]))
})

test('a delayed initial code read and overlapping saves cannot wipe a newer alias, code or entry',async()=>{
  const s=setup()
  const a=s.entry('A','CodeA'),b=s.entry('B','CodeB')
  await s.library.favorite(a,false)
  let release
  s.onRead=()=>{s.onRead=undefined; return new Promise(resolve=>{release=resolve})}
  const stale=s.full()
  await Promise.all([s.library.favorite(b,false),s.library.renameFavorite([a],a,'课程')])
  release()
  assert.deepEqual(await stale,[(await s.full())[1]])
  assert.equal(s.read().length,2)
  assert.equal(s.read()[1].alias,'课程')
  s.onRead=()=>{s.onRead=undefined; return new Promise(resolve=>{release=resolve})}
  const opening=s.library.favoriteCodes([a])
  await Promise.all([s.library.favorite(a,true),s.library.favorite(s.entry('C','CodeC'),false)])
  release()
  assert.deepEqual(await opening,[])
  assert.deepEqual(s.read().map(row=>row.url),[link('C'),b.url])
})

test('upstream v2 imports only public shares, preserves local choices and exports URL allowlist only',async()=>{
  const s=setup()
  const existing=s.entry('old','Home')
  await s.library.favorite(existing,false)
  await s.library.renameFavorite(s.read(),existing,'本机备注')
  const ignored=item('private')
  ignored.session.mode='personal'
  const file=item('file')
  file.isShareLink=false
  const mixed=item('signed')
  mixed.session.sourceLink.normalizedUrl+='?token=secret&pwd=unsafe'
  const coded=item('fromUrl','')
  coded.session.sourceLink.normalizedUrl+='?pwd=Qw34'
  const data=body([item('old','Other','冲突'),item('new','Ab12','资料'),ignored,file,mixed,coded])
  data.categories.accounts={cookie:'secret',session:'private'}
  s.body=backup(data)
  const original=s.body
  assert.equal(await s.library.restore(),2)
  assert.equal(await s.library.restore(),0)
  assert.equal(s.body,original)
  assert.deepEqual(s.opened,[['source',1],['source',1]])
  assert.deepEqual((await s.full()).map(row=>[row.url,row.alias,row.code]),[
    [existing.url,'本机备注','Home'],[link('new'),'资料','Ab12'],[link('fromUrl'),undefined,'Qw34']])
  s.library.persist('history',(await s.full()).concat(s.entry('album%23A'),s.entry('a%3Fpwd%3DSecret')))
  assert.match(s.db.get('history'),/album%23A/)
  assert.doesNotMatch(s.db.get('history'),/Secret/)
  assert.doesNotMatch(s.db.get('history'),/资料|本机备注|Ab12|Qw34/)
  s.db.set('accent','private')
  s.db.set('compact','secret')
  s.db.set('remember','secret')
  assert.equal(await s.library.save(),true)
  assert.doesNotMatch(s.output,/Home|Ab12|Qw34|secret|private|本机备注|资料|cookie|token|history|passcode|code/i)
  assert.deepEqual(JSON.parse(s.output).favorites,[{url:existing.url},{url:link('new')},{url:link('fromUrl')}])
  const revived=setup()
  revived.body=s.output
  assert.equal(await revived.library.restore(),3)
  assert.equal(revived.vault.size,0)
})

test('original Dart backup numeric tokens survive verification even when they exceed JS integer precision',async()=>{
  const s=setup()
  const data=body([item('big')])
  data.recordId='replace-me'
  const raw=JSON.stringify(data).replace('"replace-me"','9223372036854775807')
  s.body='{\n "format": "asterlink-backup-v2", "sha256": "'+digest(raw)+'",\n "data": '+raw+'\n}'
  assert.equal(await s.library.restore(),1)
  s.body=s.body.replace('5807','5806')
  await assert.rejects(s.library.restore(),/校验/)
})

test('unreadable local data, malformed imports and cancellation do not replace existing records or export files',async()=>{
  for(const broken of ['{','{}','null','[{}]',JSON.stringify([{url:link('valid')},{url:'invalid'}])]) {
    const s=setup()
    s.db.set('favorites',broken)
    s.body=plain([{url:link('new')}])
    await assert.rejects(s.library.restore())
    await assert.rejects(s.library.favorite(s.entry('new','Ab12'),false))
    await assert.rejects(s.library.save())
    assert.equal(s.vault.size,0)
    assert.equal(s.db.get('favorites'),broken)
    assert.deepEqual(s.opened,[['source',1]])
  }
  const s=setup()
  await s.library.favorite(s.entry('keep','Safe'),false)
  const before=s.db.get('favorites')
  for(const raw of ['{',plain([{url:link('new')},{url:'https://bad.invalid/a'}]),
    JSON.stringify({format:'asterlink-backup-v2',data:{package:'com.wenxi.app'},sha256:'bad'}),
    JSON.stringify({kind:'wenxiohos.library.v1',format:'asterlink-backup-v2',favorites:[item('bad')]})]){
    s.body=raw
    await assert.rejects(s.library.restore())
    assert.equal(s.db.get('favorites'),before)
  }
  s.cancel=true
  assert.equal(await s.library.restore(),-1)
  assert.equal(await s.library.save(),false)
})

test('failure while restoring preferences, codes or deleting a favorite rolls back earlier edits',async()=>{
  const s=setup()
  const prior=s.entry('existing','Kept')
  await s.library.favorite(prior,false)
  s.db.set('history','[{"url":"https://pan.quark.cn/s/old"}]')
  const old=new Map(s.db),vault=new Map(s.vault)
  s.onRead=async()=>{throw Error('locked')}
  await assert.rejects(s.library.favoriteCodes([prior]),/locked/)
  await assert.rejects(s.library.renameFavorite(s.read(),prior,'blocked'),/locked/)
  assert.deepEqual(s.db,old)
  s.onRead=undefined
  s.fail=1
  s.body=JSON.stringify({kind:'wenxiohos.library.v1',favorites:[{url:link('new')}],remember:false,compact:true})
  await assert.rejects(s.library.restore())
  assert.deepEqual(s.db,old)
  s.fail=1
  await assert.rejects(s.library.favorite(prior,true))
  assert.deepEqual(s.db,old)
  assert.deepEqual(s.vault,vault)
  let writes=0
  s.onPut=async()=>{if(++writes===2)throw Error('fixture')}
  s.body=backup(body([item('one'),item('two')]))
  await assert.rejects(s.library.restore())
  assert.deepEqual(s.db,old)
  assert.deepEqual(s.vault,vault)
})

test('official app codes keep literal plus and percent after saving, without going to history or backups',async()=>{
  const s=setup()
  const link=s.entry('deep')
  link.code='A%2B+B'
  await s.library.favorite(link,false)
  assert.equal((await s.full())[0].code,'A%2B+B')
  assert.equal(s.read()[0].code,'')
  assert.ok(!JSON.stringify([...s.db]).includes('A%2B+B'))
  await s.library.save()
  assert.ok(!s.output.includes('A%2B+B'))
  await assert.rejects(s.library.favorite({...link,code:'bad\ncode'},false))
  assert.equal((await s.full())[0].code,'A%2B+B')
})
test('drive order is local and an unsuccessful flush restores the prior choice',()=>{
  const s=setup()
  assert.equal(s.library.driveLayout(),'')
  const value=JSON.stringify({order:['uc','quark'],hidden:['baidu']})
  s.library.saveDriveLayout(value)
  assert.equal(s.library.driveLayout(),value)
  s.fail=1
  assert.throws(()=>s.library.saveDriveLayout('{}'))
  assert.equal(s.library.driveLayout(),value)
})

test('file display follows a drive across opens and does not store paths or accounts',()=>{
  const s=setup(), defaults={grid:false,order:'名称',reverse:false}
  const layout={grid:true,order:'时间',reverse:true}
  assert.deepEqual(s.library.browserDisplay('quark'),defaults)
  s.library.saveBrowserDisplay('quark',{...layout, path:'/dir', account:'do not persist'})
  const reopened=new s.library.constructor({})
  assert.deepEqual(reopened.browserDisplay('quark'),layout)
  assert.deepEqual(reopened.browserDisplay('baidu'),defaults)
  assert.equal(s.db.size,1)
  const [key,value]=s.db.entries().next().value
  assert.deepEqual(JSON.parse(value),layout)
  s.fail=1
  assert.throws(()=>reopened.saveBrowserDisplay('quark',defaults))
  assert.deepEqual(s.library.browserDisplay('quark'),layout)
  for(const bad of ['{','null','[]','{}',JSON.stringify({...layout,order:'path'}),JSON.stringify({...layout,reverse:'false'})]){
    s.db.set(key,bad)
    assert.deepEqual(reopened.browserDisplay('quark'),defaults)
  }
  reopened.saveBrowserDisplay('unknown',layout)
  reopened.saveBrowserDisplay('baidu',{...layout,order:'路径'})
  assert.equal(s.db.size,1)
  for(const order of ['名称','时间','类型','大小']){
    reopened.saveBrowserDisplay('baidu',{...layout,order})
    assert.deepEqual(s.library.browserDisplay('baidu'),{...layout,order})
  }
})

test('public query IDs survive backup and history without their codes or private parameters',async()=>{
  const s=setup()
  const originals=['https://pan.baidu.com/share/init?surl=ABC_1&pwd=Ba12',
    'https://pan.wo.cn/?shareId=ABC_1&shareCode=Wo_12',
    'https://www.123pan.com/?sk=ID-B&accessCode=Pa12',
    'https://url.ctfile.com/#/f/123-abc?p=CT12',
    'https://pan.xunlei.com/s/ID-B?pass_code=XL12',
    'https://yun.139.com/share?linkID=ABC&pwd=Mo12']
  const urls=['https://pan.baidu.com/share/init?surl=ABC_1','https://pan.wo.cn/?shareId=ABC_1',
    'https://www.123pan.com/?sk=ID-B','https://url.ctfile.com/#/f/123-abc',
    'https://pan.xunlei.com/s/ID-B','https://yun.139.com/share?linkID=ABC']
  const passcodes=['Ba12','Wo_12','Pa12','CT12','XL12','Mo12']
  const incoming=(url,passcode='')=>({isShareLink:true,session:{mode:'share',sourceLink:{kind:'cloudShare',normalizedUrl:url,passcode}}})
  const entries=originals.map(url=>incoming(url))
  entries.push(incoming('https://pan.baidu.com/share/init?surl=Mismatch&pwd=XX12','YY12'),
    incoming('https://www.123pan.com/?sk=ID-X&signature=secret'),
    incoming('https://yun.139.com/share?linkID=X&access_token=private'))
  s.body=backup(body(entries))
  assert.equal(await s.library.restore(),urls.length)
  assert.deepEqual((await s.full()).map(link=>link.url),urls)
  assert.deepEqual((await s.full()).map(link=>link.code),passcodes)
  assert.deepEqual(s.read().map(link=>link.code),urls.map(()=>''))
  s.library.persist('history',await s.full())
  assert.deepEqual(s.library.read('history').map(link=>link.url),urls)
  await s.library.save()
  assert.deepEqual(JSON.parse(s.output).favorites.map(saved=>saved.url),urls)
  const publicData=s.output+JSON.stringify(Array.from(s.db))
  for(const code of [...passcodes,'Mismatch','secret','private']) assert.ok(!publicData.includes(code),code)
  const next=setup()
  next.body=s.output
  assert.equal(await next.library.restore(),urls.length)
  assert.deepEqual((await next.full()).map(link=>link.code),urls.map(()=>''))
})
