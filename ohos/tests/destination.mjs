import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { destinationIssue, filterFiles, sameFile } from '../entry/src/main/ets/cloud/Files.ts'

const source = readFileSync(new URL('../entry/src/main/ets/cloud/Destination.ets', import.meta.url), 'utf8')
  .split('  @Builder')[0].replace(/^import .+$/gm, '')
  .replace(/@Component\s+export struct Destination/, 'class Destination').replaceAll('@State ', '') + '\n}'
class Scroller { scrollToIndex() {} scrollEdge() {} }
const Destination = new Function('destinationIssue', 'filterFiles', 'sameFile', 'namePinyin', 'ListScroller',
  'CustomDialogController', 'NameDialog', 'DialogAlignment', 'ScrollAlign', 'Edge', 'touchFeedback', 'AccountStore',
  stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn Destination')(
  destinationIssue, filterFiles, sameFile, undefined, Scroller, class { close() {} }, () => {}, {}, {}, {}, () => {},
  {watching:()=>()=>true})
const panel = readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets', import.meta.url), 'utf8')
const dismiss = panel.match(/onWillDismiss: (\(event: DismissSheetAction\)[^]*?\n        })/)[1]
const requestDismiss = new Function('event', stripTypeScriptTypes('(' + dismiss + ')(event)', {mode:'transform'}))
const folder = id => ({id, name:id, folder:true})
const tick = () => new Promise(resolve => setImmediate(resolve))

function picker(mode, conflict=false){
  const reads=[],writes=[],messages=[]
  const same=(id,modified,bytes)=>({...folder(id),name:'照片',modified,bytes})
  const selected={id:'original',name:'目标.txt',folder:false,bytes:19}
  const tree={
    '0':[folder('alpha'),folder('beta')],
    alpha:[same('first',1,40),same('second',2,20),folder('other')],
    beta:[same('third',3,30)],
    second:[folder('unrelated'),...(conflict?[{...selected,id:'existing'}]:[])]
  }
  const owner={connect:async()=>{},list:async id=>{reads.push(id);return tree[id]??[]}}
  const view=Object.assign(new Destination(),{
    platform:'quark',source:mode==='move'?'original-parent':'',copying:mode==='copy',
    owner,selection:[selected],
    commit:async(parent,directory,path)=>writes.push([parent,directory?.id,path.map(f=>f.id)]),
    getUIContext:()=>({getPromptAction:()=>({showToast:o=>messages.push(o.message)})}),
    onBackReady:fn=>{view.back=fn},onError:error=>assert.fail(error)
  })
  view.aboutToAppear()
  return {view,reads,writes,messages,tree}
}

test('move, save and cross-drive filtering leave the exact selected parent visible and never select by name',async()=>{
  for(const mode of ['move','save','copy']){
    const {view,reads,writes}=picker(mode)
    await tick()
    const old=view.rows[1]
    view.search(' ALP ')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha'])
    view.choose(old)
    assert.equal(view.parent(),'0')
    view.choose(view.rows[0])
    await tick()
    assert.equal(view.query,'')
    view.search('照片')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha','first','second'])
    const before=view.rows[1]
    const label=view.rows[2].label
    assert.notEqual(before.label,label)
    view.sortBy('时间')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha','second','first'])
    assert.equal(view.rows[1].label,label)
    view.choose(before)
    assert.deepEqual(reads,['0','alpha'])
    view.choose(view.rows[1])
    await tick()
    assert.equal(view.parent(),'second')
    assert.ok(view.location.includes('alpha') && view.location.includes(label))
    view.search('no result')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha','second'])
    assert.equal(view.matchCount,0)
    assert.ok(view.rows.at(-1).selected)
    await view.accept()
    assert.deepEqual(writes,[])
    assert.equal(view.back(),true)
    assert.equal(view.query,'')
    assert.equal(view.parent(),'second')
    await view.accept()
    assert.deepEqual(writes,[['second','second',['alpha','second']]])
    assert.deepEqual(reads,['0','alpha','second'])
  }
})

test('the full unfiltered directory remains authoritative for conflicts, including non-folder entries',async()=>{
  for (const mode of ['move','save','copy']){
    const {view,writes,reads,messages}=picker(mode,true)
    await tick()
    view.choose(view.rows[0])
    await tick()
    view.search('照片')
    view.sortBy('大小')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha','first','second'])
    view.sortBy('大小')
    assert.deepEqual(view.rows.map(r=>r.item.id),['alpha','second','first'])
    view.choose(view.rows[1])
    await tick()
    view.search('unrelated')
    view.sortBy('名称')
    assert.match(view.issue,/同名/)
    view.search('')
    await view.accept()
    assert.match(messages.at(-1),/同名/)
    assert.deepEqual(writes,[])
    assert.deepEqual(reads,['0','alpha','second'])
  }
})

test('ambiguous same-ID rows stay disabled and replacing the visible path cannot redirect a submit',async()=>{
  const {view,writes,reads,messages,tree}=picker('move')
  tree['0'].push(folder('duplicate'),{...folder('duplicate'),name:'other'})
  await tick()
  view.search('duplicate')
  assert.equal(view.rows.length,1)
  assert.equal(view.rows[0].disabled,true)
  view.choose(view.rows[0])
  assert.deepEqual(reads,['0'])
  view.search('alpha')
  view.choose(view.rows[0])
  await tick()
  view.path=[folder('beta')]
  await view.accept()
  assert.match(messages.at(-1),/变化/)
  assert.deepEqual(writes,[])
})

test('switching a save destination clears the filter and invalidates previous rows with matching names',async()=>{
  const writes=[]
  const owner=id=>({connect:async()=>{},list:async parent=>parent==='0'?[{...folder(id),name:'相同目录'}]:[]})
  const manual={owner:owner('a'),choices:()=>[{id:'a'},{id:'b'}],current:entry=>entry===manual.owner,
    verify:async()=>{},select:async id=>{manual.owner=owner(id)},recall:async(_owner,rows)=>({path:[],levels:[],rows})}
  const view=Object.assign(new Destination(),{owner:manual.owner,manual,selection:[folder('source')],
    commit:async parent=>writes.push(parent),onError:error=>assert.fail(error)})
  view.aboutToAppear()
  await tick()
  view.search('相同')
  const old=view.rows[0]
  await view.switchOwner(1)
  assert.equal(view.query,'')
  view.choose(old)
  assert.equal(view.parent(),'0')
  view.choose(view.rows[0])
  await tick()
  await view.accept()
  assert.deepEqual(writes,['b'])
})

function sheet() {
  const reads = [], writes = [], errors = []
  const write = (kind, parent) => new Promise(resolve => writes.push({kind, parent, resolve}))
  const view = Object.assign(new Destination(), {
    source:'origin', selection:[folder('moving')],
    owner:{
      list:id => new Promise((resolve,reject) => reads.push({id, resolve, reject})),
      writeName:id => write('new', id)
    },
    commit:id => write('move', id),
    onBackReady:fn => { view.back = fn },
    onError:error => errors.push(error)
  })
  view.aboutToAppear()
  reads[0].resolve([folder('a'), folder('sibling')])
  return {view, reads, writes, errors}
}

test('back during a destination read discards a late child and keeps the parent locked until verified', async () => {
  for (const childFirst of [true,false]) {
    const {view, reads, writes, errors} = sheet()
    await tick()
    view.choose(view.rows[0])
    assert.equal(view.back(), true)
    assert.equal(view.parent(), '0')
    assert.deepEqual(reads.map(r=>r.id), ['0','a','0'])
    if (childFirst) {
      reads[1].reject(Error('expired'))
      await tick()
      assert.equal(view.busy, true)
    }
    await view.accept()
    await view.createFolder('new')
    assert.deepEqual(writes, [])
    reads[2].resolve([folder('parent-only')])
    await tick()
    if (!childFirst) {
      reads[1].resolve([folder('child-only')])
      await tick()
    }
    assert.deepEqual(view.rows.map(row=>row.item.id), ['parent-only'])
    assert.deepEqual(errors, [])
    assert.equal(view.busy, false)
    assert.equal(view.back(), false)
  }
})

test('CTFile keeps equal folder IDs in different workspaces distinct, including both roots and folder creation', async () => {
  const spaces=['45','46'].map(spaceId=>({...folder('@ctfile:'+spaceId),spaceId,space:true}))
  const moving={...folder('d4'),spaceId:'45'}
  const other={...folder('d4'),name:'target',spaceId:'46'}
  const writes=[], messages=[]
  const view=Object.assign(new Destination(),{
    platform:'ctfile',source:'0',selection:[moving],
    owner:{
      async moveFolders(path,active){
        assert.ok(active())
        if(!path.length)return spaces
        if(path.length>1)return []
        return [path[0].spaceId==='45'?moving:other]
      },
      async createMoveFolder(path,name,active){assert.ok(active());writes.push(['create',path.map(r=>r.id),name])}
    },
    commit:async(parent,_dir,path)=>{writes.push(['move',path.map(r=>r.id),parent])},
    getUIContext:()=>({getPromptAction:()=>({showToast:o=>messages.push(o.message)})}),
    onError:error=>assert.fail(error)
  })
  view.aboutToAppear()
  await tick()
  assert.equal(view.spaces,true)
  await view.accept()
  assert.match(messages.at(-1),/空间/)
  view.choose(view.rows.find(row=>row.item.id==='@ctfile:45'))
  await tick()
  assert.equal(view.rows.find(row=>row.item.id==='d4').disabled,true)
  await view.accept()
  assert.match(messages.at(-1),/当前/)
  view.choose(view.rows.find(row=>row.item.id==='@ctfile:46'))
  await tick()
  assert.equal(view.parent(),'0')
  await view.accept()
  view.choose(view.rows.find(row=>row.item.id==='d4'))
  await tick()
  await view.createFolder('folder')
  await tick()
  await view.accept()
  assert.deepEqual(writes,[
    ['move',['@ctfile:46'],'0'],
    ['create',['@ctfile:46','d4'],'folder'],
    ['move',['@ctfile:46','d4'],'d4']
  ])
})

test('rapid back through two levels ignores the superseded parent and preserves the latest conflict check', async () => {
  const {view, reads, writes, errors} = sheet()
  await tick()
  view.choose(view.rows[0])
  reads[1].resolve([folder('b')])
  await tick()
  view.choose(view.rows.find(row=>row.item.id === 'b'))
  assert.equal(view.back(), true)
  assert.equal(view.parent(), 'a')
  assert.equal(view.back(), true)
  assert.equal(view.parent(), '0')
  assert.deepEqual(reads.map(r=>r.id), ['0','a','b','a','0'])
  reads[4].resolve([folder('moving')])
  reads[3].reject(Error('expired'))
  reads[2].resolve([])
  await tick()
  assert.deepEqual(errors, [])
  assert.equal(view.rows[0].disabled, true)
  assert.match(view.issue, /同名/)
  assert.deepEqual(writes, [])
})

test('back and repeated taps cannot interrupt or repeat a destination write', async () => {
  for (const kind of ['new','move']) {
    const {view, reads, writes} = sheet()
    await tick()
    view.choose(view.rows[0])
    reads[1].resolve([])
    await tick()
    const saving = kind === 'new' ? view.createFolder('new') : view.accept()
    assert.equal(view.back(), true)
    view.close = () => assert.fail('closed while writing')
    view.cancel()
    for (const reason of ['SLIDE_DOWN', 'TOUCH_OUTSIDE']) {
      requestDismiss.call({destinationBack:view.back}, {reason, dismiss:view.close})
    }
    await view.open([])
    await view.accept()
    await view.createFolder('new')
    assert.equal(view.parent(), 'a')
    assert.deepEqual(writes.map(w=>[w.kind,w.parent]), [[kind,'a']])
    assert.deepEqual(reads.map(r=>r.id), ['0','a'])
    writes[0].resolve()
    await saving
    if (kind === 'new') {
      assert.deepEqual(reads.map(r=>r.id), ['0','a','a'])
      reads[2].resolve([folder('new')])
      await tick()
    }
    assert.equal(view.saving, false)
    assert.equal(writes.length, 1)
  }
})

test('a dismissed sheet ignores late errors and queued write taps even before disappearance finishes', async () => {
  for (const close of ['button', 'gesture']) {
    const {view, reads, writes, errors} = sheet()
    await tick()
    view.choose(view.rows[0])
    if (close === 'button') view.cancel()
    else {
      assert.equal(view.back(), true)
      let dismissed = false
      requestDismiss.call({destinationBack:view.back}, {dismiss:()=>{ dismissed = true }})
      assert.equal(dismissed, true)
      reads[2].reject(Error('stale parent'))
    }
    reads[1].reject(Error('stale child'))
    await tick()
    assert.deepEqual(errors, [])
    assert.deepEqual(writes, [])
  }
  const {view, writes} = sheet()
  await tick()
  view.cancel()
  view.accept()
  view.createFolder('late')
  assert.deepEqual(writes, [])
})

test('the move checkmark stays inactive in the original folder and while filtering or loading', async()=>{
  const {view,writes}=picker('move')
  view.source='0'
  await tick()
  assert.equal(view.issue,'已在当前文件夹')
  assert.equal(view.canConfirm(),false)
  view.choose(view.rows[0])
  assert.equal(view.canConfirm(),false)
  await tick()
  assert.equal(view.canConfirm(),true)
  view.search('照片')
  assert.equal(view.canConfirm(),false)
  view.search('')
  assert.equal(view.canConfirm(),true)
  await view.accept()
  assert.deepEqual(writes,[['alpha','alpha',['alpha']]])
  view.aboutToDisappear()
  assert.equal(view.canConfirm(),false)
})
