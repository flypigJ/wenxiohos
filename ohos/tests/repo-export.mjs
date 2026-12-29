import assert from 'node:assert/strict'
import test from 'node:test'
import { stripTypeScriptTypes } from 'node:module'
import * as os from 'node:os'
import * as path from 'node:path'
import * as sys from 'node:fs'
import { execFileSync } from 'node:child_process'
import { githubRoute } from '../entry/src/main/ets/cloud/Files.ts'

const code = sys.readFileSync(new URL('../entry/src/main/ets/cloud/RepoExport.ets', import.meta.url), 'utf8')
  .split('@Component')[0].replace(/^import .+$/gm, '')
const make = new Function('util','fs','rcp','githubRoute',
  stripTypeScriptTypes(code, {mode:'transform'}) + '\nreturn {Archive,RepoJob,pathValid,listChoices}')
const util = {
  TextEncoder: class {encodeInto(text) { return new TextEncoder().encode(text) }},
  TextDecoder: {create: () => ({decodeToString: data => new TextDecoder().decode(data)})}
}
const fs = {
  OpenMode: { CREATE: sys.constants.O_CREAT, WRITE_ONLY: sys.constants.O_WRONLY, TRUNC: sys.constants.O_TRUNC },
  write: (fd, bytes) => sys.writeSync(fd, new Uint8Array(bytes)),
  open: (p, mode) => ({fd: sys.openSync(p, mode)}),
  fsync: sys.fsyncSync, close: sys.closeSync
}
const {Archive, pathValid, listChoices} = make(util, fs, {}, githubRoute)
const entry = (name, size = 3) => ({ path: name, mode: '100644', type: 'blob', size, sha: '0'.repeat(40) })

test('Directory listing guards nested paths, symlinks, submodules, large files and truncated API responses', () => {
  for (const name of ['../bad','/abs','./bad','a/b/../file','a\\evil','C:/auto','a//b','a/nul.txt','a/b.']) {
    assert.equal(pathValid(name), false, name)
  }
  assert.equal(pathValid('src/中文/space +#.ts'), true)
  const rows = listChoices({truncated: false, tree: [
    entry('src/中文/space +#.ts'), entry('../outside'),
    {...entry('symlink'), mode:'120000'}, {...entry('nested'),type:'commit',mode:'160000'},
    entry('big',64*1024*1024+1), entry('Foo'),entry('foo')
  ]}, 'https://raw.githubusercontent.com/example/r/ref/')
  assert.equal(rows[0].url,'https://raw.githubusercontent.com/example/r/ref/src/%E4%B8%AD%E6%96%87/space%20%2B%23.ts')
  assert.ok(rows.slice(1,5).every(r => r.unavailable && r.url === ''))
  assert.ok(rows[6].unavailable)
  assert.throws(() => listChoices({truncated:true,tree:[entry('demo.ts')]},''),/截断/)
  assert.throws(() => listChoices({truncated:false,tree:Array.from({length:501}, (_,i)=>entry(String(i)))},''),/500/)
})

test('Git tree snapshot and ZIP export pin raw links and preserve UTF-8 paths, binary data, empty files, CRC and lengths',async t => {
  const tmp = sys.mkdtempSync(path.join(os.tmpdir(),'wenxi-zip-'))
  t.after(()=>sys.rmSync(tmp,{recursive:true,force:true}))
  const api = 'https://api.github.com/repos/example/demo'
  const sha = 'a'.repeat(40)
  const prefix = 'https://raw.githubusercontent.com/example/demo/' + sha + '/docs/'
  const archive = path.join(tmp,'check.zip')
  const visits = []
  const fixtures = new Map([
    [api+'/commits?per_page=1&sha=main',[{sha,commit:{tree:{sha:'first'}}}]],
    [api+'/git/trees/first',{truncated:false,tree:[{type:'tree',path:'docs',sha:'second'}]}],
    [api+'/git/trees/second?recursive=1',{truncated:false,tree:[entry('子目录/测试.bin',5),entry('empty',0)]}],
    [prefix+encodeURIComponent('子目录')+'/'+encodeURIComponent('测试.bin'),Uint8Array.of(0,255,17,33,9)],
    [prefix+'empty',new Uint8Array(0)]
  ])
  class Request {constructor(url){this.url = url}}
  const session = { close(){},cancel(){},async fetch(req) {
    visits.push(req.url)
    assert.equal(req.configuration.transfer.autoRedirect,false)
    assert.equal(req.headers.Authorization,undefined)
    const item = fixtures.get(req.url)
    assert.ok(item,req.url)
    const data = item instanceof Uint8Array ? item : new TextEncoder().encode(JSON.stringify(item))
    if (data.byteLength > 0) {
      await Promise.all([req.destination(data.buffer.slice(0,2)),req.destination(data.buffer.slice(2))])
    }
    return {statusCode:200}
  }}
  const {RepoJob} = make(util, fs, {Request,createSession:()=>session}, githubRoute)
  const job = new RepoJob()
  const files = await job.plan('https://github.com/example/demo/tree/main/docs','')
  assert.equal(job.revision,sha)
  assert.equal(job.label,'docs')
  assert.deepEqual(files.map(f=>f.name),['子目录/测试.bin','empty'])
  const progress=[]
  await job.archive(archive,files,(n,total,name)=>progress.push([n,total,name]))
  assert.deepEqual(progress.at(-1),[2,5,'empty'])
  assert.deepEqual(visits,Array.from(fixtures.keys()))
  const result = execFileSync('python3',['-c',[
    'import sys, zipfile, json',
    'with zipfile.ZipFile(sys.argv[1]) as z:',
    ' assert z.testzip() is None',
    ' print(json.dumps({name: z.read(name).hex() for name in z.namelist()}))'
  ].join('\n'),archive],{encoding:'utf8'})
  assert.deepEqual(JSON.parse(result),{'子目录/测试.bin':'00ff112109', empty:''})
  job.cancel()
  await assert.rejects(job.plan('https://github.com/example/demo',''),/取消/)
})

test('ZIP writer refuses missing bytes or unsafe paths before publishing central directory', async t => {
  const tmp = sys.mkdtempSync(path.join(os.tmpdir(),'wenxi-zip-'))
  t.after(()=>sys.rmSync(tmp,{recursive:true,force:true}))
  const output = sys.openSync(path.join(tmp,'check.zip'),'w')
  const zip = new Archive(output)
  try {
    await assert.rejects(zip.begin('../payload'),/路径/)
    await zip.begin('short.bin')
    await zip.chunk(Uint8Array.of(12,44).buffer)
    await assert.rejects(zip.end(4),/大小/)
  } finally {
    sys.closeSync(output)
  }
})
