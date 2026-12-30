// Queue state only. No task payloads, local files, account data or platform requests.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const panel = read('TransferPanel.ets')
const methods = (from,to) => panel.slice(panel.indexOf('  private '+from),panel.indexOf('  private '+to))
const source = [read('TransferModel.ts'),read('Folder.ts'),read('Queue.ets'),'class Panel {',
  methods('groupDownloads()', 'toast('), methods('async operate(', 'update('),
  methods('exportable(', 'expand('),'}'].join('\n')
const load = new Function('request','AccountStore','touchFeedback','fs','$r',
  stripTypeScriptTypes(source,{mode:'transform'}) +
  '\nreturn {Queue,Phase,Download,Panel,active,DownloadFilter,Delivery,downloadFilters,matchesDownload}')
const turn = () => new Promise(resolve => setImmediate(resolve))

function fixture(){
  const State = {INITIALIZED:1,RUNNING:2,PAUSED:3,COMPLETED:4,WAITING:5,FAILED:6,RETRYING:7,REMOVED:8,STOPPED:9}
  const states=new Map(), log=[], hooks={}, blocked=new Set()
  const agent={
    State,
    async show(id){return {progress:{state:states.get(id),sizes:[],processed:0}}},
    async getTask(_,id){
      await hooks.open?.(id)
      return {
        async pause(){
          log.push('pause '+id)
          await hooks.pause?.(id)
          states.set(id,State.PAUSED)
        },
        async start(){
          log.push('start '+id)
          await hooks.start?.(id)
          states.set(id,State.RUNNING)
        },
        async resume(){log.push('resume '+id); states.set(id,State.RUNNING)},
        async setMaxSpeed(){await hooks.limit?.(id)}
      }
    },
    async remove(id){log.push('remove '+id); await hooks.remove?.(id); states.delete(id)}
  }
  const types=load({agent},{ownerAvailable:(_,owner)=>!blocked.has(owner)},()=>{},{accessSync:()=>false},()=>{})
  const {Queue,Phase,Download,Panel}=types
  Queue.initialized=true
  Queue.save=()=>true
  Queue.schedule=()=>{}
  const view=Object.assign(new Panel(),{messages:[],selected:[],tab:0,statusFilter:types.DownloadFilter.All,
    activeTab:true,loginRevision:0,uploads:false,settings:false,refreshReviews(){},
    refresh(){this.rows=Queue.all();this.groupDownloads()},toast(s){this.messages.push(s)}})
  function add(id,phase=Phase.Running,kind='system'){
    const item=Object.assign(new Download(),{tid:id,phase})
    Queue.index.items.push(item)
    states.set(id,phase===Phase.Ready?State.INITIALIZED:phase===Phase.Paused?State.PAUSED:
      phase===Phase.Waiting?State.WAITING:State.RUNNING)
    if(kind!=='system'){
      const job={async pause(){log.push('pause '+id);await hooks.pause?.(id)}}
      if(kind==='range'){item.rangeLanes=8;item.wifi=true;item.received=315}
      if(kind==='hls')Queue.hls.set(id,job)
      else Queue.fast.set(id,job)
    }
    return item
  }
  const configure=n=>Queue.configure(n,false,0,false)
  return {...types,add,view,states,State,log,hooks,configure,blocked}
}

test('a lower limit keeps older live transfers and pauses excess system, HLS and range tasks in place',async()=>{
  const {Queue,Phase,add,configure,log}=fixture()
  configure(5)
  const first=add('first'),system=add('system',Phase.Waiting),range=add('range',Phase.Running,'range')
  const hls=add('hls-1',Phase.Running,'hls'),plain=add('plain',Phase.Running,'parallel'),next=add('next',Phase.Ready)
  const job=Queue.fast.get(range.tid)
  await Queue.tick()
  configure(1)
  await Queue.tick()
  assert.deepEqual(log.sort(),['pause hls-1','pause plain','pause range','pause system'])
  assert.equal(first.phase,Phase.Running)
  for(const row of [range,hls,plain,system])assert.equal(row.phase,Phase.Paused)
  assert.equal(next.phase,Phase.Ready)
  assert.equal(Queue.fast.get(range.tid),job)
  assert.deepEqual([range.received,range.rangeLanes,range.wifi],[315,8,true])
  configure(2)
  await Queue.tick()
  assert.equal(log.at(-1),'start next')
  assert.equal(system.phase,Phase.Paused)
})

test('a changed limit blocks new starts and resumes even while the system is opening or applying a rate',async()=>{
  for(const wait of ['open','limit']){
    const {Queue,Phase,add,configure,hooks,log,states,State}=fixture()
    configure(2)
    add('first')
    const second=add('second',Phase.Ready)
    if(wait==='limit'){second.limit=16;states.set('second',State.PAUSED)}
    const gate=Promise.withResolvers()
    hooks[wait]=()=>gate.promise
    const tick=Queue.tick()
    await turn()
    configure(1)
    gate.resolve()
    await tick
    assert.deepEqual(log,[],wait)
    assert.equal(second.phase,Phase.Ready)
  }
})

test('an admitted system start which finishes after a reduction is paused before any successor starts',async()=>{
  const {Queue,Phase,add,configure,hooks,log}=fixture()
  configure(2)
  add('first')
  const second=add('second',Phase.Ready)
  add('third',Phase.Ready)
  const gate=Promise.withResolvers()
  hooks.start=()=>gate.promise
  const tick=Queue.tick()
  await turn()
  configure(1)
  gate.resolve()
  await tick
  assert.deepEqual(log,['start second','pause second'])
  assert.equal(second.phase,Phase.Paused)
})

test('foreground reconciliation counts system-started tasks and retries a denied pause without starting more',async()=>{
  const {Queue,Phase,add,configure,hooks,log,states,State}=fixture()
  configure(1)
  add('first')
  const outside=add('outside',Phase.Paused)
  add('pending',Phase.Ready)
  states.set('outside',State.RUNNING)
  hooks.pause=()=>{throw Error('busy')}
  await Queue.tick(true)
  assert.equal(outside.phase,Phase.Running)
  assert.deepEqual(log,['pause outside'])
  assert.match(Queue.controlWarning,/暂停/)
  hooks.pause=undefined
  await Queue.tick()
  assert.equal(outside.phase,Phase.Paused)
  assert.deepEqual(log,['pause outside','pause outside'])
  assert.equal(Queue.controlWarning,'')
})

test('foreground reconciliation queued during a system handle lookup must finish before the next admission',async()=>{
  const {Queue,Phase,add,configure,hooks,log,State,states}=fixture()
  configure(1)
  const paused=add('old',Phase.Paused),newer=add('new',Phase.Ready)
  const gate=Promise.withResolvers()
  hooks.open=()=>gate.promise
  const tick=Queue.tick()
  await turn()
  states.set('old',State.RETRYING)
  await Queue.tick(true)
  gate.resolve()
  await tick
  await Queue.tick()
  assert.deepEqual(log,[])
  assert.equal(paused.phase,Phase.Waiting)
  assert.equal(newer.phase,Phase.Ready)
})

test('a mixed bulk action locks taps, freezes waiting admissions and retains failed selections',async()=>{
  const {Queue,Phase,add,configure,hooks,log,view}=fixture()
  configure(2)
  const a=add('a'),b=add('b'),c=add('c',Phase.Ready)
  view.selected=['a','b','c']
  const gate=Promise.withResolvers()
  hooks.pause=id=>{if(id==='a')throw Error('busy'); return gate.promise}
  const bulk=view.operate([a,b,c],'pause')
  await turn()
  const repeat=view.operate([a,b,c],'remove')
  await Queue.tick()
  gate.resolve()
  await Promise.all([bulk,repeat])
  assert.deepEqual(log,['pause a','pause b'])
  assert.equal(c.phase,Phase.Paused)
  assert.deepEqual(view.selected,['a'])
  assert.match(view.messages[0],/2 项.*1 项/)
})

test('resume keeps the logged-out task selected and sends the remaining ready rows through the normal cap',async()=>{
  const {Phase,add,configure,log,view,blocked}=fixture()
  configure(1)
  const rows=['a','b','c'].map(id=>add(id,Phase.Paused))
  rows[0].owner='revoked'
  blocked.add('revoked')
  view.selected=rows.map(item=>item.tid)
  await view.operate(rows,'resume')
  assert.deepEqual(log,['resume b'])
  assert.deepEqual(view.selected,['a'])
  assert.match(view.messages[0],/登录/)
})

test('a delayed resume can request login only for the same visible download and uninterrupted view',async()=>{
  for(const mode of ['same','completed','back','filter','uploads','settings','inspect','select','leave','removed','replaced','done']){
    const {Queue,Phase,add,configure,view,blocked,hooks}=fixture()
    configure(1)
    const row=add('paused',Phase.Paused)
    Object.assign(row,{owner:'expired',platform:'quark',file:'old'})
    blocked.add(row.owner)
    add('next',Phase.Ready)
    view.refresh()
    const opened=[]
    view.onRetryLogin=item=>{opened.push(item);return true}
    // The login verdict is already available. A different task can still
    // delay Queue.batch inside the final scheduler reconciliation.
    let release
    hooks.open=()=>new Promise(resolve=>{release=resolve})
    const resume=view.operate([row],'resume')
    await turn()
    assert.equal(typeof release,'function')
    if(mode==='completed')view.chooseTab(2)
    if(mode==='back'){view.chooseTab(2);view.chooseTab(0)}
    if(mode==='filter'){view.chooseStatus(1);view.chooseStatus(0)}
    if(mode==='uploads'){view.toggleUploads();view.toggleUploads()}
    if(mode==='settings'){view.toggleSettings();view.toggleSettings()}
    if(mode==='inspect')view.inspecting=true
    if(mode==='select'){view.toggle(row.tid);view.toggle(row.tid)}
    if(mode==='leave')view.activeTab=false
    if(mode==='removed')Queue.index.items=Queue.index.items.filter(item=>item!==row)
    if(mode==='replaced')row.file='different'
    if(mode==='done')row.phase=Phase.Done
    view.refresh()
    release()
    await resume
    assert.deepEqual(opened,mode==='same'?[row]:[],mode)
    assert.equal(view.operating,false,mode)
    assert.deepEqual(view.messages,[],mode)
  }
})

test('the oldest running transfer survives even if a formerly older task is resumed first in the list',async()=>{
  const {Queue,Phase,add,configure,log}=fixture()
  configure(2)
  const paused=add('older',Phase.Paused),running=add('running')
  await Queue.tick()
  await Queue.resume(paused)
  configure(1)
  await Queue.tick()
  assert.deepEqual(log,['resume older','pause older'])
  assert.equal(running.phase,Phase.Running)
  assert.equal(paused.phase,Phase.Paused)
})

test('overlapping automatic pause, user pause and removal settle once, without a late resume or a duplicate removal',async()=>{
  const {Queue,add,configure,log,hooks}=fixture()
  configure(1)
  add('first')
  const second=add('second')
  const gate=Promise.withResolvers()
  hooks.pause=()=>gate.promise
  const tick=Queue.tick()
  await turn()
  const overlap=[Queue.pause(second),Queue.remove(second),Queue.remove(second),Queue.resume(second)]
  await turn()
  assert.deepEqual(log,['pause second'])
  gate.resolve()
  await Promise.all([tick,...overlap])
  assert.deepEqual(log,['pause second','remove second'])
  assert.deepEqual(Queue.all().map(x=>x.tid),['first'])
})

test('primary tabs and their secondary statuses partition the live queue without mixing file and export failures',()=>{
  const {view,add,Phase,Delivery,DownloadFilter:F,downloadFilters,matchesDownload}=fixture()
  for (const phase of Object.values(Phase)) add(phase,phase)
  add('export',Phase.Done).delivery=Delivery.Failed
  add('review',Phase.Done).delivery=Delivery.Review
  add('absent',Phase.Invalid).delivery=Delivery.Failed
  view.refresh()
  for (const row of view.rows) {
    assert.equal([1,2].filter(tab=>matchesDownload(row,tab)).length,1)
    for (const tab of [0,1,2]) {
      const choices=downloadFilters(tab).slice(1)
      const accepted=choices.filter(status=>matchesDownload(row,tab,status))
      assert.equal(accepted.length,matchesDownload(row,tab)?1:0)
    }
  }
  const picked=(tab,status)=>{
    view.chooseTab(tab)
    view.chooseStatus(downloadFilters(tab).indexOf(status))
    view.groupDownloads()
    return view.matching().map(item=>item.tid).sort()
  }
  assert.deepEqual(picked(1,F.Active),[Phase.Ready,Phase.Running,Phase.Waiting].sort())
  assert.deepEqual(picked(1,F.Paused),[Phase.Paused])
  assert.deepEqual(picked(1,F.Failed),[Phase.Failed])
  assert.deepEqual(picked(1,F.Lost),[Phase.Lost])
  view.chooseTab(2)
  assert.equal(view.statusFilter,F.All)
  assert.deepEqual(picked(2,F.Invalid),[Phase.Invalid,'absent'].sort())
  assert.deepEqual(picked(2,F.Delivery),['export','review'])
  assert.deepEqual(picked(2,F.Normal),[Phase.Done])
  view.chooseTab(0)
  assert.equal(view.statusFilter,F.All)
  assert.equal(view.matching().length,view.rows.length)
})

test('filtered groups preserve whole-folder progress but only select and delete visible rows',async()=>{
  const {Queue,view,add,Phase,DownloadFilter:F,log}=fixture()
  const rows=[add('failed',Phase.Failed),add('ready',Phase.Paused),add('saved',Phase.Done)]
  for(const item of rows) Object.assign(item,{batchId:'tree',batchTitle:'Folder',safePath:['Folder',item.tid]})
  add('other',Phase.Failed)
  view.statusFilter=F.Failed
  view.refresh()
  const group=view.buckets.find(g=>g.id==='tree')
  assert.equal(group.count,3)
  assert.equal(group.done,1)
  assert.equal(view.visibleCount,2)
  assert.equal(view.exportable(group),false)
  view.selectGroup(group)
  assert.deepEqual(view.selected,['failed'])
  view.selectVisible()
  assert.deepEqual(view.group().map(row=>row.tid),['other','failed'])
  view.selectVisible()
  assert.deepEqual(view.selected,[])
  view.selectGroup(group)
  let confirm
  view.getUIContext=()=>({showAlertDialog:options=>{confirm=options}})
  view.askRemove(view.group())
  assert.match(confirm.message,/1 个任务/)
  confirm.secondaryButton.action()
  await turn()
  assert.deepEqual(log,['remove failed'])
  assert.deepEqual(Queue.all().map(row=>row.tid),['other','saved','ready'])
  assert.equal(view.visibleCount,1)
})

test('status changes, new reservations and filter switches invalidate an open delete confirmation',async()=>{
  for(const edit of ['phase','replacement','tab','add']){
    const {view,add,Phase,DownloadFilter:F,log}=fixture()
    const first=add('first',Phase.Failed)
    add('second',Phase.Failed)
    view.statusFilter=F.Failed
    view.refresh()
    view.selectVisible()
    let confirm
    view.getUIContext=()=>({showAlertDialog:options=>{confirm=options}})
    view.askRemove(view.group())
    if(edit==='phase')first.phase=Phase.Done
    if(edit==='replacement')first.file='new'
    if(edit==='tab')view.chooseTab(2)
    if(edit==='add')add('new',Phase.Failed)
    view.refresh()
    confirm.secondaryButton.action()
    await turn()
    if(edit==='add')assert.deepEqual(log,['remove first','remove second'])
    else {
      assert.deepEqual(log,[])
      assert.match(view.messages[0],/重新选择/)
    }
  }
})

test('a stale group action never resumes an item outside the visible filter',async()=>{
  const {view,add,Phase,DownloadFilter:F,log}=fixture()
  const first=add('first',Phase.Failed),second=add('second',Phase.Failed)
  view.statusFilter=F.Failed
  view.refresh()
  second.phase=Phase.Paused
  await view.operate([first,second],'resume')
  assert.deepEqual(log,[])
  assert.equal(view.visibleCount,1)
  assert.equal(first.phase,Phase.Failed)
  assert.equal(second.phase,Phase.Paused)
})

test('a stale delete selection cannot apply to a reused system task ID',async()=>{
  const {Queue,add,view,log}=fixture()
  const current=add('same')
  await view.operate([{...current,file:'older'}],'remove')
  assert.equal(Queue.all()[0],current)
  assert.deepEqual(log,[])
})

test('partial bulk deletion retires a confirmation, preserves failures and retries just the selected remainder',async()=>{
  const {Queue,add,view,log,hooks}=fixture()
  const a=add('a'),b=add('b')
  view.selected=['a','b']
  let dialog
  view.getUIContext=()=>({showAlertDialog:options=>{dialog=options}})
  hooks.remove=id=>{if(id==='b')throw Error('busy')}
  view.askRemove([a,b])
  dialog.secondaryButton.action()
  await turn()
  dialog.secondaryButton.action()
  await turn()
  assert.deepEqual(view.selected,['b'])
  assert.deepEqual(log,['remove a','remove b'])
  assert.deepEqual(Queue.all(),[b])
  hooks.remove=undefined
  await view.operate(Queue.all(),'remove')
  assert.deepEqual(view.selected,[])
  assert.deepEqual(log,['remove a','remove b','remove b'])
})

test('a completed sandbox file stays active and cannot be deleted while staging or publishing', async()=>{
  for(const stage of ['Pending','Saving']){
    const {Queue,Phase,add,view,log,Delivery,DownloadFilter:F,matchesDownload}=fixture()
    const item=add('local',Phase.Done)
    Object.assign(item,{batchId:'docs',delivery:Delivery[stage],systemFolder:true})
    const result=await Queue.batch([item],'remove')
    assert.deepEqual(log,[])
    assert.equal(result.applied,0)
    assert.deepEqual(result.retained,[item.tid])
    assert.equal(matchesDownload(item,1,F.Active),true)
    assert.equal(matchesDownload(item,2),false)
    assert.equal(matchesDownload(item,0,F.Normal),false)
    view.getUIContext=()=>({showAlertDialog:()=>assert.fail('no delete confirmation for a protected file')})
    view.askRemove([item])
    assert.match(view.messages.at(-1),/保存/)
    item.delivery=Delivery.Saved
    assert.equal(matchesDownload(item,2,F.Normal),true)
    await Queue.remove(item)
    assert.deepEqual(log,['remove local'])
  }
})

test('a completed transfer entering delivery while the deletion dialog is open is kept',async()=>{
  const {Phase,add,view,log,Delivery}=fixture()
  const row=add('finished')
  row.delivery=Delivery.Pending
  let dialog
  view.getUIContext=()=>({showAlertDialog:v=>{dialog=v}})
  view.askRemove([row])
  assert.ok(dialog)
  row.phase=Phase.Done
  dialog.secondaryButton.action()
  await turn()
  assert.deepEqual(log,[])
  assert.match(view.messages.at(-1),/已变化|保存/)
})

test('a transfer still marked for future delivery remains deletable before it finishes',async()=>{
  const {Queue,Phase,add,log,Delivery}=fixture()
  const row=add('active',Phase.Paused)
  row.delivery=Delivery.Pending
  await Queue.remove(row)
  assert.deepEqual(log,['remove active'])
})
