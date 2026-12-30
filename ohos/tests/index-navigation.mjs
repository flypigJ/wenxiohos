// Exercise the actual navigation methods around asynchronous local favorite reads.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
const index = read('pages/Index.ets')
const method = name => {
  const start = index.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(start >= 0, name)
  return index.slice(start, index.indexOf('\n  }', start) + 4)
}
const code = [read('core/Providers.ts'), read('core/Links.ts'),
  'class Index {', ...['go','routeBack','syncRoute','saved','open','searchResult','fill','switchTab','inputCurrent','paste','scan','receive'].map(method), '}']
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const board = {getSystemPasteboard: () => board}
const scanner = {}
const { Index, parseLinks } = new Function('canList','pasteboard','scanBarcode','canIUse',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn {Index,parseLinks}')(id => id === 'quark', board, scanner, () => true)
const url = 'https://pan.quark.cn/s/fixture'
const flush = () => new Promise(resolve => setImmediate(resolve))

function view(page = 'search') {
  const names = page ? [page] : []
  const writes = []
  const pending = []
  const target = parseLinks(url)[0]
  const model = Object.assign(new Index(), {
    tab: 0, page, mediaUrl: '', favorites: [target], remember: true, history: [],
    openRevision: 0, parseRevision: 0, favoriteRevision: 1,
    stopCommand() {}, refreshAccounts() {},
    toast() {},
    library: {
      persist(_key,items) { writes.push(items) },
      favoriteCodes(items) { return new Promise(resolve => pending.push(code =>
        resolve(code === null ? [] : items.map(item => ({ ...item, code }))))) }
    },
    routes: {
      getAllPathName: () => names.slice(),
      pushPathByName: name => names.push(name),
      clear: () => { names.length = 0 },
      size: () => names.length,
      pop: () => names.pop()
    }
  })
  return {model, pending, names, writes}
}

test('a saved share opens in one tap both from search and from home, after reading its code', async () => {
  for (const page of ['search','']) {
    const {model, pending, names, writes} = view(page)
    model.searchResult(url)
    assert.equal(pending.length, 1)
    pending.shift()('Ab12')
    await flush()
    assert.deepEqual(names, page ? ['search','cloud'] : ['cloud'])
    assert.equal(model.selected.url, url)
    assert.equal(model.selected.code, 'Ab12')
    assert.equal(model.web, false)
    assert.equal(writes.length, 1)
    assert.equal(writes[0][0].code, '')
  }
})

test('leaving and reopening search, changing the pasted link or removing the favorite cancels a late read', async () => {
  for (const action of ['return', 'paste', 'remove', 'tab']) {
    const {model, pending, names, writes} = view(action === 'return' ? 'search' : '')
    model.searchResult(url)
    if (action === 'return') { model.routeBack('search'); model.syncRoute(); model.go('search') }
    if (action === 'paste') model.fill(url + '2')
    if (action === 'tab') { model.switchTab(3); model.switchTab(0) }
    pending.shift()(action === 'remove' ? null : 'Ab12')
    await flush()
    assert.ok(!names.includes('cloud'), action)
    assert.equal(writes.length, 0, action)
  }
})

test('a newly chosen result takes precedence over a pending favorite', async () => {
  const {model, pending, names, writes} = view()
  model.searchResult(url)
  model.searchResult(url + '2')
  pending.shift()('Ab12')
  await flush()
  assert.deepEqual(names, ['search','cloud'])
  assert.equal(model.selected.url, url + '2')
  assert.equal(writes.length, 1)
})

test('a late paste or scan cannot replace a new share, input, tab or search navigation', async () => {
  for (const op of ['paste', 'scan']) {
    for (const action of ['text', 'share', 'search', 'cloud', 'tab', 'failure', 'current']) {
      const { model, names } = view('')
      let resolve, reject
      const data = new Promise((yes, no) => { resolve = yes; reject = no })
      const messages = []
      board.getData = scanner.startScanForResult = () => data
      model.context = () => ({})
      model.toast = value => messages.push(value)
      model.fill('before')
      const pending = model[op]()
      if (action === 'text') model.fill('new input')
      if (action === 'share') { model.received = 'new share'; model.receive() }
      if (['search', 'cloud', 'failure'].includes(action)) model.go('search')
      if (action === 'cloud') model.searchResult(url + '2')
      if (action === 'tab') { model.switchTab(2); model.switchTab(0) }
      const stack = names.slice()
      const text = action === 'current' ? url : model.raw
      if (action === 'failure') reject(new Error('cancelled'))
      else resolve({ getPrimaryText: () => url, originalValue: url })
      await pending
      assert.equal(model.raw, text, op + '/' + action)
      assert.deepEqual(names, stack)
      assert.deepEqual(messages, [])
    }
  }
})

test('a second tap while opening a downloading video cannot revoke the first playback window', () => {
  let revision = 0
  const queue = {
    playback() {
      const id = ++revision
      return { bytes: 8192, valid: () => revision === id }
    }
  }
  const body = ['playDuringDownload','play','syncRoute','go','routeBack'].map(method).join('\n')
  const Page = new Function('Queue', stripTypeScriptTypes('class Page {\n' + body + '\n}', {mode:'transform'}) +
    ';return Page')(queue)
  const {model, names} = view('')
  const page = Object.assign(new Page(), model, {tab:2})
  const item = {name:'test.mp4'}
  page.playDuringDownload(item)
  const first = page.downloading
  page.playDuringDownload(item)
  assert.deepEqual(names,['media'])
  assert.equal(revision,1)
  assert.ok(first.valid())
  assert.equal(page.mediaSize,8192)
  assert.ok(page.mediaCloud)
  assert.deepEqual(page.playlist,[])
  page.routeBack('media')
  page.syncRoute()
  assert.equal(page.downloading,undefined)
  page.playDuringDownload(item)
  assert.equal(revision,2)
  assert.equal(first.valid(),false)
  assert.ok(page.downloading.valid())
})
