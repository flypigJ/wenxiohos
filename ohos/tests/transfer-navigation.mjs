import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
const index = read('pages/Index.ets')
const panel = read('transfers/TransferPanel.ets').split('export struct TransferPanel {')[1]
const methods = (source, names) => names.split(' ').map(name => {
  const start = source.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'))
  assert.notEqual(start, -1, name)
  return source.slice(start, source.indexOf('\n  }', start) + 4)
}).join('\n')
const navBack = index.match(/\.onBackPressed\(([^]*?)\)\s*\.onShown/)[1]
const code = [
  'class Home {',
  methods(index, 'go routeBack bindCloudBack bindCloudLogin cloudVisible whenCloudVisible resumeCloud shown ' +
    'onPageShow onPageHide syncRoute openTransfers bindTransferBack systemCloudBack systemTransferBack ' +
    'onBackPress transferCurrent playDuringDownload play transferPage'),
  'navBack(name:string) { return (' + navBack + ')() }', '}',
  'class Panel {', methods(panel, 'aboutToAppear aboutToDisappear syncTimer reconcile previous open'), '}',
  'class Uploads {', methods(read('transfers/UploadList.ets'), 'openFolder dismissed'), '}'
].join('\n')
const load = new Function('TransferPanel', 'Queue', 'UploadQueue', 'providers', 'setInterval', 'clearInterval',
  'Phase', 'kind', 'isMedia', 'uploadFolder', stripTypeScriptTypes(code, {mode:'transform'}) +
    '\nreturn {Home,Panel,Uploads}')

function host(tab = 1) {
  const paths = [], visits = [], timers = new Set(), owner = {id:'quark'}
  const events = {reads:0, requests:0, drives:[], alerts:[]}
  let timer = 0, props
  const queue = {
    all:()=>[], verify:()=>true, path:item=>item.name, reconcile:async()=>{},
    playback() { events.requests++; return {bytes:8192, valid:()=>true} },
    onExpiredOriginal(fn) { events.expire = fn }
  }
  const {Home, Panel, Uploads} = load(value => { props = value }, queue, {location:()=>({platform:owner.id})},
    [owner], () => { timers.add(++timer); return timer }, id => timers.delete(id),
    {Done:1}, ()=>'media', name=>name.endsWith('.mp4'), ()=>true)
  const page = Object.assign(new Home(), {
    ready:true, foreground:true, tab, page:'', openRevision:0, mediaUrl:'', selected:{platform:owner.id},
    routes: {getAllPathName:()=>paths.slice(), size:()=>paths.length, pop:()=>paths.pop(),
      pushPathByName:name=>{paths.push(name); visits.push(name)}},
    toast:message=>events.alerts.push(message), drive:(...args)=>events.drives.push(args),
    refreshAccounts:()=>{events.reads++}, tint:()=>'', frosted:()=>false, floating:()=>false
  })
  function update(view) {
    page.transferPage(view.nested)
    const sync = props.activeTab !== view.activeTab || props.foreground !== view.foreground
    Object.assign(view, props)
    if (sync) view.syncTimer()
  }
  function mount(nested = true) {
    page.transferPage(nested)
    const view = Object.assign(new Panel(), props, {timer:-1, selected:[], loginRevision:0,
      folderRevision:0, exportRevision:0, refresh() {}})
    view.aboutToAppear()
    return view
  }
  function cloud() {
    if (!tab) page.go('search')
    page.go('cloud')
    const stop = page.bindCloudBack(()=>{events.reads++; return true})
    page.shown('cloud')
    return stop
  }
  return {page, paths, visits, events, timers, cloud, mount, update, Uploads}
}

test('a transfer visit retains the same cloud panel and returns through selection and settings first', () => {
  for (const tab of [0, 1, 2]) {
    const {page, paths, visits, events, cloud, mount} = host(tab)
    cloud()
    const bound = page.cloudBack, link = page.selected, previous = paths.slice()
    page.ready = false
    page.openTransfers()
    assert.deepEqual(paths, previous)
    page.ready = true
    page.openTransfers()
    page.openTransfers()
    assert.deepEqual(paths, [...previous, 'transfers'])
    assert.equal(page.onBackPress(), true)
    const view = mount()
    page.shown('transfers')
    view.selected = ['id']
    view.inspecting = true
    assert.equal(page.navBack('transfers'), true)
    assert.equal(view.inspecting, false)
    view.settings = true
    view.onBack(view.panelBack)
    assert.equal(view.settings, false)
    assert.equal(page.onBackPress(), true)
    assert.deepEqual(view.selected, [])
    assert.equal(paths.at(-1), 'transfers')
    view.onBack(view.panelBack)
    view.onBack(view.panelBack)
    page.shown('cloud')
    view.aboutToDisappear()
    assert.deepEqual(paths, previous)
    assert.deepEqual(visits, [...previous, 'transfers'])
    assert.equal(page.selected, link)
    assert.equal(page.cloudBack, bound)
    assert.equal(page.tab, tab)
    assert.equal(events.reads, 0)
    assert.equal(page.onBackPress(), true)
    assert.equal(events.reads, 1)
  }
})

test('a stale back button cannot close a new visit, and expiry during pop waits for onShown', async () => {
  const {page, paths, mount, cloud, events, timers} = host()
  cloud()
  page.openTransfers()
  const old = mount()
  page.onBackPress()
  let result
  page.bindCloudLogin(() => {
    page.whenCloudVisible().then(value => { result = value })
    return true
  })
  assert.equal(events.expire('quark', 'current'), true)
  await Promise.resolve()
  assert.equal(result, undefined)
  page.shown('cloud')
  await Promise.resolve()
  assert.equal(result, true)
  page.openTransfers()
  const next = mount()
  assert.equal(timers.size, 1)
  old.onBack(old.panelBack)
  old.aboutToDisappear()
  assert.deepEqual(paths, ['cloud', 'transfers'])
  next.onBack(next.panelBack)
  assert.deepEqual(paths, ['cloud'])
})

test('only the visible list polls, and local playback, previews and streaming return to that list', async () => {
  const {page, paths, mount, update, cloud, timers, events} = host(2)
  const root = mount(false)
  assert.equal(timers.size, 1)
  cloud()
  update(root)
  assert.equal(timers.size, 0)
  page.openTransfers()
  const view = mount()
  assert.equal(timers.size, 1)
  page.onPageHide()
  update(view)
  assert.equal(timers.size, 0)
  view.onPlayDuringDownload({name:'video.mp4'})
  assert.equal(events.requests, 0)
  page.onPageShow()
  update(view)
  for (const name of ['video.mp4', 'preview.pdf', 'active']) {
    if (name === 'active') view.onPlayDuringDownload({name})
    else await view.open({name}, false)
    view.onPlayDuringDownload({name})
    update(view)
    assert.equal(timers.size, 0)
    assert.equal(page.preview, name === 'preview.pdf')
    assert.deepEqual(paths, ['cloud', 'transfers', 'media'])
    assert.equal(page.navBack('media'), false)
    page.routeBack('media')
    page.shown('transfers')
    update(view)
    assert.equal(timers.size, 1)
    assert.equal(page.page, 'transfers')
    assert.equal(page.mediaUrl, '')
    assert.equal(page.downloading, undefined)
  }
  assert.equal(events.requests, 1)
  page.navBack('transfers')
  view.aboutToDisappear()
  assert.equal(timers.size, 0)
  page.shown('cloud')
  assert.deepEqual(paths, ['cloud'])
})

test('the original account can expire under transfers, but sign-in waits for the same visible panel', async () => {
  for (const action of ['return', 'replace', 'exit']) {
    const {page, cloud, mount, events} = host()
    const stop = cloud()
    let result
    page.bindCloudLogin((platform, owner) => {
      if (owner !== 'current') return false
      page.whenCloudVisible().then(value => { result = value })
      return true
    })
    page.openTransfers()
    const view = mount()
    view.onPlay('local.mp4', 'video')
    assert.equal(events.expire('quark', 'other'), false)
    assert.equal(events.expire('other', 'current'), false)
    assert.equal(events.expire('quark', 'current'), true)
    page.shown('cloud')
    page.routeBack('media')
    page.shown('transfers')
    await Promise.resolve()
    assert.equal(result, undefined)
    page.onBackPress()
    page.onPageHide()
    if (action === 'replace') {
      page.bindCloudBack(()=>true)
      stop()
    }
    if (action === 'exit') page.routeBack('cloud')
    page.shown('cloud')
    await Promise.resolve()
    if (action === 'return') assert.equal(result, undefined)
    page.onPageShow()
    await Promise.resolve()
    assert.equal(result, action === 'return')
  }
})

test('a child never replaces a cloud account or opens a target through a late sheet callback', () => {
  const {page, events, cloud, mount, Uploads} = host(2)
  const root = mount(false)
  root.onOpen('quark', 'upload')
  root.onTemporary('quark', 'temporary')
  assert.equal(events.drives.length, 2)
  cloud()
  page.openTransfers()
  const view = mount()
  for (const source of [root, view]) {
    source.onOpen('quark', 'upload')
    source.onTemporary('quark', 'temporary')
    assert.equal(source.onRetryLogin({}), false)
  }
  const entry = {item:{id:'upload', platform:'quark'}}
  const uploads = Object.assign(new Uploads(), {live:view=>view.item, clearResults(){},
    allowOpen:false, onOpen:()=>assert.fail('nested target opened')})
  uploads.openFolder(entry)
  uploads.opening = entry
  uploads.dismissed()
  assert.equal(events.drives.length, 2)
  assert.equal(page.page, 'transfers')
})
