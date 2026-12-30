// Directory picker, downloaded files, descriptors and writes are all synthetic.
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import assert from 'node:assert/strict'

const source = ['TransferModel.ts', 'Folder.ts', 'FolderWriter.ets', 'FolderExport.ets', 'DownloadDestination.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8'))
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const build = new Function('Queue', 'fs', 'fileUri', 'picker', 'util', 'canIUse',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn {FolderExport,sections,Phase,Download,DownloadDestination,ExportDirectory}')
const context = { filesDir: '/app/files', cacheDir: '/app/cache' }
const downloads = context.filesDir + '/transfers'
const dest = '/storage/Users/currentUser/Download'

function fixture() {
  const rows = [], files = new Map(), handles = new Map(), output = [], writes = []
  let seq = 0
  const state = { capability: true, choice: ['file://docs' + dest], current: true, picked: 0 }
  const put = (path, type = 'file', contents = '') => {
    const entry = { type, contents, ino: BigInt(++seq), path }
    files.set(path, entry)
    return entry
  }
  for (const path of [context.filesDir, context.cacheDir, downloads, dest]) put(path, 'dir')
  const stat = entry => {
    if (!entry) throw new Error('private path not found')
    return { ino: entry.ino, size: entry.contents.length, mtime: 2, ctime: 5,
      isDirectory: () => entry.type === 'dir', isFile: () => entry.type === 'file',
      isSymbolicLink: () => entry.type === 'link' }
  }
  const fs = {
    OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, NOFOLLOW: 4, DIR: 8, NONBLOCK: 16 },
    async lstat(path) { return stat(files.get(path)) },
    async stat(fd) { return stat(handles.get(fd)) },
    async access(path) { return files.has(path) },
    async open(input, mode) {
      if (!(mode & 4) || !(mode & 16)) throw new Error('unsafe open')
      const path = input.startsWith('file://docs') && state.resolved ? state.resolved : input.replace('file://docs', '')
      if (mode & 2) {
        if (!path.startsWith(context.cacheDir + '/') || files.has(path)) throw new Error('unsafe create')
        put(path)
      }
      const entry = files.get(path)
      if (!entry || entry.type === 'link' || !!(mode & 8) !== (entry.type === 'dir')) throw new Error('bad type')
      const fd = ++seq
      handles.set(fd, entry)
      return { path, name: path.split('/').at(-1), fd }
    },
    async close(file) { if (!handles.delete(file.fd)) throw new Error('double close') },
    async mkdir(path) {
      state.onCreate?.(path, put)
      if (!path.startsWith(dest + '/') || files.has(path)) throw new Error('outside or exists')
      put(path, 'dir')
    },
    async copyFile(src, dst) {
      const from = handles.get(src), to = handles.get(dst)
      writes.push(from.path)
      to.contents = state.short ? from.contents.slice(1) : from.contents
      state.duringCopy?.(from, put)
    },
    async fsync() {},
    async moveFile(from, to, mode) {
      if (mode !== 1 || files.has(to) || !to.startsWith(dest + '/')) throw new Error('may not overwrite')
      put(to, 'file', files.get(from).contents)
      files.delete(from)
      output.push(to)
    },
    async unlink(path) {
      if (!path.startsWith(context.cacheDir + '/')) throw new Error('outside private stage')
      files.delete(path)
    }
  }
  const Queue = { all: () => rows.slice(), path: row => downloads + '/' + row.file }
  const picker = {
    DocumentSelectOptions: class {}, DocumentSelectMode: { FOLDER: 11 },
    DocumentViewPicker: class {
      async select(options) {
        state.picked++
        if (options.selectMode !== 11 || options.maxSelectNumber !== 1) throw new Error('wrong picker')
        await state.pick?.()
        return state.choice
      }
    }
  }
  const { FolderExport, sections, Phase, Download, DownloadDestination, ExportDirectory } = build(Queue, fs,
    { FileUri: class { isRemoteUri() { return !!state.remote } } }, picker,
    { generateRandomUUID: () => String(++seq).padStart(32, '0') }, () => state.capability)
  for (const dir of ['A', 'B']) {
    const row = Object.assign(new Download(), { name: 'data.mp4', batchId: 'batch', batchTitle: 'Videos',
      file: String(++seq).padStart(32, '0') + '_data.mp4', tid: dir, phase: Phase.Done,
      owner: 'one', platform: 'quark', safePath: ['Videos', dir, 'data.mp4'], relativePath: '../../ignored',
      received: 3, total: 3, expectedSize: 3 })
    rows.push(row)
    put(Queue.path(row), 'file', dir.repeat(3))
  }
  rows[0].batchEmptyPaths = [['Videos', 'A', 'empty']]
  const group = sections(rows)[0]
  const save = progress => FolderExport.save(context, group, () => state.current, progress)
  const clean = () => {
    assert.equal(handles.size, 0)
    assert.equal([...files.keys()].filter(path => path.startsWith(context.cacheDir + '/')).length, 0)
    assert.ok(rows.every(row => !row.busy))
  }
  DownloadDestination.prepareSystem=async()=>new ExportDirectory(dest,await fs.lstat(dest))
  const saveDirs=paths=>DownloadDestination.saveEmptyFolders(context,undefined,paths,()=>state.current)
  return { state, put, rows, files, group, output, writes, save, saveDirs, clean, Phase, path: Queue.path }
}

test('export once into a fresh sibling, retain empty directories and distinct files with the same name', async () => {
  const f = fixture(), progress = []
  f.put(dest + '/Videos', 'dir')
  f.put(dest + '/Videos/A/data.mp4', 'file', 'keep')
  assert.equal(await f.save((done, total) => progress.push([done, total])), 2)
  assert.equal(f.state.picked, 1)
  assert.deepEqual(progress, [[1, 2], [2, 2]])
  assert.deepEqual(f.output, [dest + '/Videos (1)/A/data.mp4', dest + '/Videos (1)/B/data.mp4'])
  assert.equal(f.files.get(f.output[0]).contents, 'AAA')
  assert.equal(f.files.get(f.output[1]).contents, 'BBB')
  assert.equal(f.files.get(dest + '/Videos/A/data.mp4').contents, 'keep')
  assert.equal(f.files.get(dest + '/Videos (1)/A/empty').type, 'dir')
  assert.ok(f.rows.every(row => f.files.has(f.path(row))))
  f.clean()
})

test('cancel, unavailable folder access and remote or invalid folder grants never open any payload', async () => {
  for (const mode of ['cancel', 'unsupported', 'remote', 'wrong', 'left']) {
    const f = fixture()
    if (mode === 'cancel') f.state.choice = []
    if (mode === 'unsupported') f.state.capability = false
    if (mode === 'remote') f.state.remote = true
    if (mode === 'wrong') f.state.choice = ['file:///somewhere']
    if (mode === 'left') f.state.pick = () => { f.state.current = false }
    if (mode === 'cancel') assert.equal(await f.save(), 0)
    else await assert.rejects(f.save(), /export-(unsupported|path|stopped)/)
    assert.deepEqual(f.writes, [])
    f.clean()
  }
})

test('incomplete, cross-account or ambiguous paths cannot masquerade as a complete group', async () => {
  for (const patch of [
    f => { f.rows[1].phase = f.Phase.Paused },
    f => { f.rows[1].owner = 'two' },
    f => { f.rows[1].batchFailed = 1 },
    f => { f.rows[1].batchStopped = true },
    f => { f.rows[1] = { ...f.rows[1], tid: 'substitute' } },
    f => { f.rows[1].file = f.rows[1].name = 'a'.repeat(33) },
    f => { f.rows[1].file = '../not-a-payload' },
    f => { f.rows[1].file = '/outside/private' },
    f => { f.rows[1].safePath = undefined },
    f => { f.rows[1].safePath = ['Videos', '..', 'other'] },
    f => { f.rows[1].safePath = ['Videos', 'a', 'data.mp4'] },
    f => { f.rows[1].safePath = ['Videos', 'A', 'x%2fy'] },
    f => { f.rows[0].batchEmptyPaths = [['Videos', 'A']] }
  ]) {
    const f = fixture()
    patch(f)
    await assert.rejects(f.save(), /export-(path|source)/)
    assert.equal(f.state.picked, 0)
    assert.deepEqual(f.output, [])
    f.clean()
  }
})

test('a backing filesystem resolving an invalid grant does not turn it into a valid export', async () => {
  for (const part of ['%2e%2E', 'Documents%2fElsewhere', '%5c', '%00', '%ZZ']) {
    const f = fixture()
    f.state.resolved = dest
    f.state.choice = ['file://docs/storage/Users/currentUser/' + part + '/Download']
    await assert.rejects(f.save(), /export-path/)
    assert.deepEqual(f.output, [])
    f.clean()
  }
})

test('reject short writes and source, ancestor or destination changes during copy without clobbering anything', async () => {
  for (const mode of ['short', 'source', 'source-dir', 'swapped', 'overwrite', 'stopped']) {
    const f = fixture()
    if (mode === 'short') f.state.short = true
    if (mode === 'source') f.put(f.path(f.rows[1]), 'link')
    if (mode === 'source-dir') f.put(downloads, 'link')
    const target = dest + '/Videos/A/data.mp4'
    f.state.duringCopy = () => {
      if (mode === 'swapped') f.put(dest + '/Videos', 'link')
      if (mode === 'overwrite') f.put(target, 'file', 'keep')
      if (mode === 'stopped') f.state.current = false
    }
    await assert.rejects(f.save(), /export-(write|source|path|stopped)/)
    if (mode === 'overwrite') assert.equal(f.files.get(target).contents, 'keep')
    assert.deepEqual(f.output, [])
    f.clean()
  }
})

test('a second export is locked out; interrupted work keeps the first public file and releases every handle', async () => {
  const f = fixture()
  let second
  f.state.pick = async () => { second = await f.save().catch(e => e.message) }
  await assert.rejects(f.save(done => { if (done === 1) f.state.current = false }), /export-partial/)
  assert.equal(second, 'export-busy')
  assert.equal(f.output.length, 1)
  assert.equal(f.files.get(f.output[0]).contents, 'AAA')
  f.clean()
})

test('automatic delivery keeps only genuine empty subdirectories, including a shared parent created concurrently',async()=>{
  for(const kind of ['ordinary','dir','link','file','cancelled','bad-component']){
    const f=fixture()
    if(['dir','link','file'].includes(kind)){
      f.state.onCreate=(name,put)=>{
        if(name===dest+'/Videos'){
          put(name,kind)
          throw Object.assign(new Error('already exists'),{code:13900015})
        }
      }
    }
    if(kind==='cancelled')f.state.onCreate=()=>{f.state.current=false}
    const paths=[['Videos','empty'],['Videos','More','empty']]
    if(kind==='bad-component')paths.push(['More','..'])
    if(kind==='ordinary'||kind==='dir'){
      await f.saveDirs(paths)
      await f.saveDirs(paths)
      for(const row of paths)assert.equal(f.files.get(dest+'/'+row.join('/')).type,'dir')
    }else {
      await assert.rejects(f.saveDirs(paths))
      assert.equal(f.files.has(dest+'/Videos/empty'),false)
      if(kind==='bad-component')assert.equal(f.files.has(dest+'/Videos'),false)
    }
    assert.equal(f.output.length+f.writes.length,0)
    f.clean()
  }
})
