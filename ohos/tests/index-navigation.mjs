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
  'class Index {', ...['go','routeBack','syncRoute','saved','open','searchResult','fill','editCode',
    'clearRecent','switchTab','inputCurrent','paste','scan','receive'].map(method), '}']
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const board = {getSystemPasteboard: () => board}
const scanner = {}
const { Index, parseLinks, libraryLink } = new Function('canList','pasteboard','scanBarcode','canIUse',
  'CustomDialogController','ShareCodeDialog','DialogAlignment','$r','touchFeedback',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn {Index,parseLinks,libraryLink}')(
    id => id === 'quark', board, scanner, () => true,
    class {constructor({builder}) {this.input = builder} open() {} close() {}},
    options => options, {}, id => id, () => {})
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

test('edited passcodes track the original URL through reordering, removal and a fresh paste', () => {
  const {model} = view('')
  const a = url + '?pwd=aaaa', b = url + '2?pwd=bbbb'
  model.fill(a + '\n' + b)
  model.editCode(model.links[1], 1)
  model.codeDialog.input.commit('C3d4')
  assert.deepEqual(model.links.map(row => row.code), ['aaaa', 'C3d4'])
  assert.equal(model.links[1].url, url + '2')
  model.fill(b + '\n' + a, true)
  assert.deepEqual(model.links.map(row => row.code), ['C3d4', 'aaaa'])
  model.fill(b + '\n' + a)
  assert.deepEqual(model.links.map(row => row.code), ['bbbb', 'aaaa'])
  model.editCode(model.links[0], 0)
  model.codeDialog.input.commit('D3e4')
  model.fill(a, true)
  model.fill(b + '\n' + a, true)
  assert.deepEqual(model.links.map(row => row.code), ['bbbb', 'aaaa'])
})

test('official Tianyi copy labels are decoded once without rewriting the share address or a second result', () => {
  const h5 = 'https://h5.cloud.189.cn/share.html#/t/First123'
  const other = 'https://cloud.189.cn/t/Second456'
  const suffix = encodeURIComponent('（访问码：m6h5）')
  for (const base of [h5, other, 'https://cloud.189.cn/web/share?code=First123']) {
    for (const label of [suffix, '（访问码：m6h5）', encodeURIComponent('(访问码: m6h5)'),
      '（' + encodeURIComponent('访问码：m6h5') + '）', '%EF%BC%88访问码：m6h5%EF%BC%89']) {
      const [row] = parseLinks(base + label)
      assert.deepEqual([row.url, row.code], [base, 'm6h5'])
      assert.equal(libraryLink(row).url, base)
    }
  }
  const markdown = '[' + h5 + suffix + '](' + h5 + suffix + ')'
  assert.deepEqual(parseLinks(markdown + '\n' + other + encodeURIComponent('（访问码：s456）'))
    .map(link => [link.url, link.code]), [[h5, 'm6h5'], [other, 's456']])
  assert.equal(parseLinks(h5 + suffix + '\n访问码：n123')[0].code, 'n123')
  assert.equal(parseLinks(h5 + '?accessCode=A123' + suffix + ' 提取码：c789')[0].code, 'A123')
  for (const invalid of [h5 + '?redirect=' + suffix, h5 + '?note=' + suffix, h5 + encodeURIComponent(suffix),
    h5 + encodeURIComponent('（访问码：abcde）'), h5 + '%EF%BC', 'https://h5.cloud.189.cn.evil.test/t/First123' + suffix]) {
    const [row] = parseLinks(invalid)
    assert.equal(row.url, invalid)
    assert.equal(row.code, '')
    assert.equal(libraryLink(row), undefined)
  }
})

test('legacy Tianyi copy labels do not invalidate the library or return as plaintext history codes', () => {
  const value = 'https://cloud.189.cn/t/Previous'
  const label = encodeURIComponent('（访问码：m6h5）')
  const records = new Map([
    ['history', JSON.stringify([{url: value + label}, {url}])],
    ['favorites', JSON.stringify([{url: value + label}, {url: value, alias: '已命名'}, {url}])]
  ])
  let fail = true
  const db = { getSync: (key, fallback) => records.get(key) ?? fallback, hasSync: key => records.has(key),
    putSync: (key, data) => records.set(key, data), deleteSync: key => records.delete(key),
    flushSync() { if (fail) {fail = false; throw new Error('storage')} } }
  const source = ['core/Providers.ts', 'core/Links.ts', 'core/Library.ets'].map(read)
    .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
  const Library = new Function('preferences', stripTypeScriptTypes(source, {mode:'transform'}) +
    '\nreturn Library')({getPreferencesSync: () => db})
  const library = new Library({})
  const prior = records.get('history')
  const recent = library.read('history')
  assert.deepEqual(recent.map(link => [link.url, link.code]), [[value,''], [url,'']])
  assert.deepEqual(library.read('favorites').map(link => [link.url, link.alias]), [[value,'已命名'], [url,undefined]])
  assert.throws(() => library.persist('history', [recent[0]], true))
  assert.equal(records.get('history'), prior)
  library.persist('history', [recent[0]], true)
  assert.deepEqual(JSON.parse(records.get('history')), [{url:value}])
})

test('explicit empty codes bypass saved codes without changing favorites or persisting input secrets', async () => {
  const {model, writes, pending} = view('')
  model.favorites[0].code = 'keep'
  model.fill(url + '?pwd=gone')
  model.editCode(model.links[0], 0)
  model.codeDialog.input.commit('')
  await model.open(model.links[0])
  assert.deepEqual([model.selected.url, model.selected.code], [url, ''])
  assert.equal(model.favorites[0].code, 'keep')
  assert.equal(pending.length, 0)
  assert.equal(writes.length, 1)
  assert.doesNotMatch(JSON.stringify(writes), /gone|keep|pwd=|manualCode/)
})

test('a stale editor, a signed URL and a fast transfer cannot supply a manual code', () => {
  const {model} = view('')
  model.fill(url)
  model.editCode(model.links[0], 0)
  const stale = model.codeDialog.input
  model.fill(url + '2')
  stale.commit('ignore')
  assert.equal(model.links[0].code, '')
  for (const address of [url + '?token=hidden', 'https://www.alipan.com/t/Item', 'https://example.com/static']) {
    model.fill(address)
    model.editCode(model.links[0], 0)
    assert.equal(model.codeDialog, undefined)
  }
})

test('deleting one recent share requires confirmation, preserves others and ignores stale dialogs', () => {
  const {model, writes} = view('')
  const initial = parseLinks(url + '\n' + url + '2')
  model.history = initial
  let dialog
  model.getUIContext = () => ({showAlertDialog(value) {dialog = value}})
  model.clearRecent(initial[0])
  dialog.primaryButton.action()
  assert.equal(writes.length, 0)
  model.clearRecent(initial[0])
  model.fill('another link')
  dialog.secondaryButton.action()
  assert.equal(writes.length, 0)
  model.fill('')
  model.clearRecent(initial[0])
  dialog.secondaryButton.action()
  assert.deepEqual(model.history, [initial[1]])
  assert.deepEqual(writes, [[initial[1]]])
  assert.deepEqual(model.favorites, [initial[0]])
  model.library.persist = () => {throw new Error('storage')}
  model.clearRecent(initial[1])
  dialog.secondaryButton.action()
  assert.deepEqual(model.history, [initial[1]])
})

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
  const body = ['transferCurrent','playDuringDownload','play','syncRoute','go','routeBack'].map(method).join('\n')
  const Page = new Function('Queue', stripTypeScriptTypes('class Page {\n' + body + '\n}', {mode:'transform'}) +
    ';return Page')(queue)
  const {model, names} = view('')
  const page = Object.assign(new Page(), model, {tab:2, foreground:true})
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
