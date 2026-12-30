// Synthetic S4 rows and transport only. Never contact an account or a browser.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { loadDrive } from './support/drive.mjs'

const files = ['core/Providers.ts', 'cloud/drives/Protocol.ts', 'cloud/AccountCookies.ets',
  'cloud/drives/Session.ets', 'media/CloudMarks.ets', 'cloud/AccountStore.ets', 'cloud/drives/Transport.ets',
  'cloud/drives/DriveV1.ts', 'cloud/drives/Factory.ets', 'cloud/ContentLinks.ts', 'cloud/Personal.ets', 'cloud/DriveLogin.ets']
const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
// These two modules each have their own "field" / "value" helpers.
const source = files.map(read).join('\n') + ['WebDisk', 'CookieDrive'].map(name =>
  '\nconst ' + name + '=(() => {\n' + read('cloud/' + name + '.ets') + '\nreturn ' + name + '})()\n').join('')
const load = new Function('webview', 'relationalStore', 'preferences', 'util', 'rcp', 'hash', 'netdiskAgent',
  stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { AccountStore, accountCookie, DriveTransport, DriveLogin, Personal, CookieDrive, WebDisk }')
const quark = 'https://drive-pc.quark.cn/1/clouddrive/'
const uc = 'https://pc-api.uc.cn/1/clouddrive/'
const pair = name => '__pus=' + name + '; __puus=test'
function auth(platform, name) {
  const cookie = { quark: pair(name), uc: pair(name), baidu: 'BDUSS=' + name, pan115: 'UID=' + name + '; CID=fake; SEID=test',
    lanzou: 'ylogin=' + name + '; phpdisk_info=test', ctfile: 'ctfile_session=' + name, tianyi: 'LOGIN_USER=' + name }[platform]
  return { platform, subject: '', client: '', device: 'test', cookie: !!cookie, access: cookie || 'token-' + name }
}

async function setup(rows = new Map()) {
  const state = { reads: 0, calls: [] }
  const db = {
    async executeSql(sql, args) {
      if (sql.startsWith('INSERT INTO') || sql.startsWith('INSERT OR REPLACE')) {
        for (let i = 0; i < args.length; i += 2) rows.set(args[i], args[i + 1])
      }
    },
    async querySql(sql) {
      const data = sql.includes('cloud_marks') ? [] : [...rows]
      let i = -1
      return { goToNextRow: () => ++i < data.length, getString: col => data[i][col], close() {} }
    },
    async createTransaction() { return { execute: db.executeSql, async commit() {}, async rollback() {} } }
  }
  const sql = { SecurityLevel: { S4: 'private' }, async getRdbStore(ctx, config) {
    assert.equal(config.encrypt, true)
    assert.equal(config.securityLevel, 'private')
    return db
  } }
  const browser = { WebCookieManager: { clearAllCookiesSync() {},
    async fetchCookie() { state.reads++; return pair('legacy') } }, WebStorage: { deleteAllData() {} } }
  const rcp = { Request: class { constructor(url, method, headers, body) { Object.assign(this, { url: new URL(url), method, headers, body }) } },
    createSession: () => ({ close() {}, async fetch(req) {
      state.calls.push(req)
      const body = await state.reply?.(req)
      return { statusCode: body?.http ?? 200, toString: () => typeof body === 'string' ? body : JSON.stringify(body ?? {}) }
    } }) }
  const api = load(browser, sql, { getPreferencesSync: () => ({ getSync: () => false }) },
    { generateRandomUUID: () => randomUUID(), TextEncoder: class { encodeInto() { return new Uint8Array() } } },
    rcp, { createHash: () => ({ update() {}, digest: () => 'test' }) }, 'test')
  const store = api.AccountStore
  await store.init({})
  const add = async (platform, name, subject = 'id-' + name) => {
    const login = auth(platform, name)
    await store.prepareLogin()
    await store.accept(store.begin(login), login, name, subject)
    store.finishLogin()
    return store.ownerId(platform)
  }
  return { store, state, rows, add, ...api }
}

test('123 manual saves use only the freshly verified second account and retire its authority on revocation or switch', async () => {
  for (const mode of ['ok','unverified','wrong-owner','conflict','revoked','switch-back','expired','revoke-post','wrong-platform','fallback']) {
    const { store, add } = await setup()
    const target = await add('pan123','B')
    const active = await add('pan123','A')
    if (mode==='wrong-platform') await add('aliyun','C')
    const binding=store.bindCopy('pan123',target,mode==='wrong-platform'?'aliyun':'pan123')
    const login=store.copyLogin(binding,'pan123')
    const calls=[]
    const rcp={
      Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
      createSession:()=>({close(){},async fetch(req){
        calls.push(req.method)
        assert.equal(req.headers.Authorization,'Bearer token-B')
        if(mode==='revoke-post')await store.forget('pan123',target)
        const data=req.method==='POST'?{taskID:'first'}:{status:2,newFileId:43}
        req.destination(new TextEncoder().encode(JSON.stringify({code:0,data})).buffer)
        return {statusCode:200}
      }})
    }
    const {Pan123}=loadDrive(['drives/RestoreTransport.ets','drives/Pan123.ets'],['Pan123'],{rcp,AccountStore:store})
    const drive=new Pan123(login,{close(){},async send(req){
      assert.equal(req.path,'/b/api/user/info')
      assert.equal(req.headers.authorization,'Bearer token-B')
      return {code:0,data:mode==='conflict'?{UID:'id-B',userId:'id-A'}:{UID:mode==='wrong-owner'?'id-A':'id-B'}}
    }})
    if(mode==='conflict')await assert.rejects(drive.identify())
    else if(mode!=='unverified')await drive.identify()
    if(mode==='revoked')await store.forget('pan123',target)
    if(mode==='fallback')Object.assign(login,store.active('pan123'))
    if(mode==='switch-back'){await store.select('pan123',target);await store.select('pan123',active)}
    if(mode==='expired')await store.expire('pan123')
    const restore=()=>drive.restore({platform:'pan123',shareId:'share',parent:'0',ancestors:[],code:'',token:'',
      items:[{id:'42',name:'example',bytes:1,folder:false,download:''}],
      details:[{id:'42',folder:false,s3:'node-1'}]},'7')
    if(mode==='ok')assert.deepEqual(await restore(),['43'])
    await assert.rejects(restore(),mode)
    assert.deepEqual(calls,mode==='ok'?['POST','GET']:mode==='revoke-post'?['POST']:[],mode)
    if(mode!=='expired')assert.equal(store.ownerId('pan123'),active)
  }
})

test('same drive copy pins only the chosen saved account, even with another login pending', async () => {
  const { store, add, accountCookie, state } = await setup()
  const b = await add('quark', 'B')
  const a = await add('quark', 'A')
  assert.deepEqual(store.copyRows('quark', 'quark'), [{ id: b, title: 'B', selected: false, expired: false }])
  assert.throws(() => store.bindCopy('quark', a, 'quark'))
  const binding = store.bindCopy('quark', b, 'quark')
  assert.equal(binding.valid(), true)
  assert.deepEqual(JSON.parse(JSON.stringify(binding)), { platform: 'quark', ownerId: b })
  assert.equal(store.verifyCopy(binding, 'id-B'), true)
  assert.equal(store.verifyCopy(binding, 'id-A', true), true)
  assert.equal(store.verifyCopy(binding, 'id-B', true), false)
  for (const id of ['', 'id-A', 'unknown']) assert.equal(store.verifyCopy(binding, id), false)
  const login = store.copyLogin(binding, 'quark')
  assert.equal(login.access, pair('B'))
  assert.equal(await store.confirm(login), true)
  await store.prepareLogin()
  assert.throws(() => store.begin(login))
  store.begin(auth('quark', 'candidate'))
  assert.equal(await accountCookie(quark, undefined, binding), pair('B'))
  assert.equal(await accountCookie(quark, login.access, binding), pair('B'))
  for (const pin of ['', pair('A'), pair('candidate')]) await assert.rejects(accountCookie(quark, pin, binding))
  for (const origin of [uc, quark + 'share', 'https://other.test/']) await assert.rejects(accountCookie(origin, undefined, binding))
  assert.equal(store.ownerId('quark'), a)
  assert.equal(await accountCookie(quark), pair('A'))
  assert.equal(state.reads, 0)
})

test('unknown identities are allowed only for active destinations on another drive', async () => {
  const { store, add } = await setup()
  const b = await add('quark', 'B')
  const unknown = await add('quark', 'C', '')
  const active = await add('quark', 'A', '')
  assert.deepEqual(store.copyRows('quark', 'quark'), [])
  assert.deepEqual(store.copyRows('quark', 'uc'), [])
  await add('xunlei', 'X', '')
  assert.deepEqual(store.copyRows('quark', 'xunlei').map(row => row.id), [b, active])
  assert.throws(() => store.bindCopy('quark', unknown, 'xunlei'))
  const binding = store.bindCopy('quark', active, 'xunlei')
  assert.equal(store.verifyCopy(binding, ''), false)
  assert.equal(store.verifyCopy(binding, 'id-X', true), false)
  assert.equal(store.copyLogin(binding, 'quark').access, pair('A'))
  await store.expire('quark')
  assert.equal(binding.valid(), false)
  assert.deepEqual(store.copyRows('quark', 'xunlei').map(row => row.id), [b])
  assert.throws(() => store.bindCopy('quark', active, 'xunlei'))
  assert.throws(() => store.bindCopy('uc', 'web', 'xunlei'))
  assert.deepEqual(store.copyRows('github', 'xunlei'), [])
})

test('forged or mutated handles and copied logins cannot authorize another account', async () => {
  const { store, add, accountCookie } = await setup()
  const b = await add('quark', 'B')
  const a = await add('quark', 'A')
  const binding = store.bindCopy('quark', b, 'quark')
  for (const fake of [{ ...binding }, { platform: 'quark', ownerId: b, valid: () => true }, null]) {
    assert.throws(() => store.copyLogin(fake, 'quark'))
    assert.equal(store.verifyCopy(fake, 'id-B'), false)
    await assert.rejects(accountCookie(quark, undefined, fake))
  }
  assert.throws(() => store.copyLogin(binding, 'uc'))
  for (const change of [{ access: pair('A') }, { platform: 'uc' }, { subject: 'id-A' }, { cookie: false },
    { verification: 'different' }, { device: 'other' }, { client: 'other' }, { quotaUser: 'other' }]) {
    const login = Object.assign(store.copyLogin(binding, 'quark'), change)
    assert.equal(store.valid(login), false)
    assert.equal(await store.confirm(login), false)
  }
  const login = store.copyLogin(binding, 'quark')
  binding.ownerId = a
  assert.equal(store.valid(login), false)
  assert.throws(() => store.copyLogin(binding, 'quark'))
  await assert.rejects(accountCookie(quark, undefined, binding))
})

test('changing notes or removing unrelated accounts is harmless, removing the inactive destination revokes its lease', async () => {
  const { store, add, accountCookie } = await setup()
  const b = await add('quark', 'B')
  const c = await add('quark', 'C')
  const a = await add('quark', 'A')
  const binding = store.bindCopy('quark', b, 'quark')
  const login = store.copyLogin(binding, 'quark')
  await store.rename('quark', b, 'second')
  await store.rename('quark', a, 'first')
  await store.forget('quark', c)
  assert.equal(binding.valid(), true)
  assert.equal(await store.confirm(login), true)
  const generation = store.watching('quark')
  await store.forget('quark', b)
  assert.equal(generation(), true)
  assert.equal(binding.valid(), false)
  assert.equal(store.valid(login), false)
  assert.equal(store.verifyCopy(binding, 'id-A', true), false)
  assert.throws(() => store.copyLogin(binding, 'quark'))
  await assert.rejects(accountCookie(quark, undefined, binding))
  assert.equal(await accountCookie(quark), pair('A'))
})

test('switching away and back, reauthentication, expiry and logout on either side invalidate a copy', async () => {
  for (const action of ['source-switch', 'dest-switch', 'source-refresh', 'dest-refresh', 'source-expire', 'source-forget', 'clear']) {
    const { store, add } = await setup()
    const b = await add('aliyun', 'B')
    const c = await add('aliyun', 'C')
    const x = await add('uc', 'X')
    const a = await add('uc', 'A')
    const binding = store.bindCopy('aliyun', b, 'uc')
    const login = store.copyLogin(binding, 'aliyun')
    assert.equal(login.access, 'token-B')
    assert.equal(await store.confirm(login), true)
    assert.equal(store.verifyCopy(binding, 'id-A', true), false)
    if (action === 'source-switch') { await store.select('uc', x); await store.select('uc', a) }
    if (action === 'dest-switch') { await store.select('aliyun', b); await store.select('aliyun', c) }
    if (action === 'source-refresh') assert.equal(await add('uc', 'A2', 'id-A'), a)
    if (action === 'dest-refresh') assert.equal(await add('aliyun', 'B2', 'id-B'), b)
    if (action === 'source-expire') await store.expire('uc')
    if (action === 'source-forget') await store.forget('uc', a)
    if (action === 'clear') await store.clear()
    assert.equal(binding.valid(), false, action)
    assert.equal(await store.confirm(login), false, action)
    assert.equal(store.verifyCopy(binding, 'id-B'), false, action)
    assert.throws(() => store.copyLogin(binding, 'aliyun'), action)
  }
})

test('legacy page cannot override a saved transport, including responses racing sign-out', async () => {
  const { store, add, state, DriveTransport } = await setup()
  await add('uc', 'A')
  const b = await add('tianyi', 'B')
  await store.select('tianyi', 'web')
  const binding = store.bindCopy('tianyi', b, 'uc')
  const login = store.copyLogin(binding, 'tianyi')
  assert.throws(() => store.bindWeb(login))
  const client = new DriveTransport(login)
  const call = { method: 'GET', path: '/api/open/user/getUserInfoForPortal.action', headers: {} }
  await client.send(call)
  assert.equal(state.calls[0].headers.Cookie, 'LOGIN_USER=B')
  assert.equal(store.legacy('tianyi'), true)
  state.reply = () => store.forget('tianyi', b)
  await assert.rejects(client.send(call), /登录状态已变更/)
  await assert.rejects(client.send(call), /登录状态已变更/)
  assert.equal(state.calls.length, 2)
  assert.equal(state.reads, 0)
})

test('a legacy download owner or a handle from another process cannot be used as a copy destination', async () => {
  const { store, add, rows, state, accountCookie } = await setup()
  await add('uc', 'source')
  const b = await add('quark', 'target')
  await store.select('quark', 'web')
  const webId = await store.downloadOwner('quark')
  assert.deepEqual(store.copyRows('quark', 'uc').map(row => row.id), [b])
  assert.deepEqual(store.copyRows('uc', 'quark'), [])
  assert.throws(() => store.bindCopy('quark', webId, 'uc'))
  const binding = store.bindCopy('quark', b, 'uc')
  assert.equal(await accountCookie(quark, undefined, binding), pair('target'))
  const restart = await setup(rows)
  assert.throws(() => restart.store.copyLogin(binding, 'quark'))
  assert.equal(restart.store.verifyCopy(binding, 'id-target'), false)
  await assert.rejects(restart.accountCookie(quark, undefined, binding))
  assert.equal(state.reads + restart.state.reads, 0)
})

test('reopened local rows must unambiguously identify distinct accounts', async () => {
  const { add, rows } = await setup()
  const b = await add('quark', 'B')
  await add('quark', 'A')
  const restored = await setup(rows)
  assert.equal(restored.store.bindCopy('quark', b, 'quark').valid(), true)
  for (const edit of [
    ([b, a]) => { b.id = a.id },
    ([b, a]) => { b.login.subject = a.login.subject },
    ([b, a]) => { b.login.access = a.login.access },
    ([b]) => { b.login.subject = 'unknown' },
    ([b]) => { b.login.access = '__pus=B' },
    ([b]) => { b.login.cookie = false },
    ([b, a]) => { a.login.subject = '' },
    entries => entries.push({ ...entries[0], id: randomUUID() }),
    entries => entries.push({ ...entries[1], id: randomUUID() })
  ]) {
    const book = JSON.parse(rows.get('quark'))
    edit(book.entries)
    const { store } = await setup(new Map([['quark', JSON.stringify(book)]]))
    assert.deepEqual(store.copyRows('quark', 'quark'), [])
    assert.throws(() => store.bindCopy('quark', b, 'quark'))
  }
})

async function copyDrive(platform) {
  const api = await setup()
  const { store, add, state } = api
  const b = await add(platform, '222', '222')
  const a = await add(platform, '111', '111')
  const binding = store.bindCopy(platform, b, platform)
  state.reply = req => {
    const path = req.url.pathname
    switch (platform) {
      case 'quark':
      case 'uc':
        return path === '/account/info' ? { success: true, data: { uid: '222' } } :
          { status: 200, code: 0, data: { list: [] } }
      case 'baidu': return { errno: 0, uk: '222', list: [] }
      case 'pan115': return { state: true, data: req.url.host === 'my.115.com' ? { user_id: '222' } : [] }
      case 'ctfile':
        if (path.endsWith('/exchange-token')) return { code: 200, token: 'issued-222', userid: '222' }
        if (path.endsWith('/manage/list')) return { code: 200, workspaces: [{ owner_id: '222', id: '89' }] }
        return { code: 200, results: [] }
      case 'lanzou':
        if (req.method === 'GET') return '<script>var vei="test"; var api="doupload.php?uid=222"</script>'
        return { zt: 2 }
      case 'pikpak': return path === '/v1/user/me' ? { sub: '222' } : { files: [] }
    }
  }
  return { ...api, binding, a, b }
}

test('DriveLogin opens inactive cookie, token and workspace adapters with the selected account on every nested request', async () => {
  for (const platform of ['quark', 'uc', 'baidu', 'pan115', 'ctfile', 'lanzou', 'pikpak']) {
    const { store, state, binding, DriveLogin, a } = await copyDrive(platform)
    const target = await DriveLogin.open(platform, binding)
    await target.connect()
    assert.deepEqual(await target.list('0'), [])
    assert.equal(store.verifyCopy(binding, await target.identify()), true)
    assert.ok(state.calls.length >= 2)
    for (const { url, headers, body } of state.calls) {
      if (platform === 'pikpak') {
        assert.equal(headers.Authorization, 'Bearer token-222')
        assert.equal(headers.Cookie, undefined)
      } else if (platform === 'ctfile' && !url.pathname.endsWith('/exchange-token')) {
        assert.equal(headers.Authorization, 'Bearer issued-222')
        assert.equal(headers.Cookie, undefined)
        if (url.pathname.endsWith('/browse/list')) assert.equal(JSON.parse(body).workspace_id, '89')
      } else {
        const expected = url.pathname === '/account/info' ? '__pus=222' : auth(platform, '222').access
        assert.equal(headers.Cookie, expected, platform)
        if (platform === 'lanzou' && url.pathname.endsWith('/doupload.php')) assert.equal(url.searchParams.get('uid'), '222')
      }
    }
    assert.equal(store.ownerId(platform), a)
    assert.equal(state.reads, 0)
    target.close()
  }
})

test('a wrong platform, wrong pin or active token cannot be paired with a different binding', async () => {
  const { DriveLogin, store, Personal, state, binding } = await copyDrive('pikpak')
  await assert.rejects(DriveLogin.open('uc', binding))
  await assert.rejects(DriveLogin.open('pikpak', { ...binding }))
  await assert.rejects(DriveLogin.open('pikpak', null))
  assert.throws(() => new Personal('pikpak', store.active('pikpak'), undefined, binding))
  const other = store.bindCopy('pikpak', binding.ownerId, 'pikpak')
  assert.throws(() => new Personal('pikpak', store.copyLogin(other, 'pikpak'), undefined, binding))
  assert.equal(state.calls.length + state.reads, 0)
  for (const platform of ['quark', 'baidu', 'ctfile']) {
    const api = await copyDrive(platform)
    await assert.rejects(async () => {
      const drive = new api.Personal(platform, undefined, auth(platform, '111').access, api.binding)
      await drive.connect()
      await drive.list('0')
    })
    assert.equal(api.state.calls.length + api.state.reads, 0)
  }
})

test('removing the inactive destination during fetch invalidates all results, including cached workspace identities', async () => {
  for (const platform of ['quark', 'uc', 'baidu', 'pan115', 'ctfile', 'lanzou', 'pikpak']) {
    const { store, state, binding, DriveLogin, b } = await copyDrive(platform)
    const target = await DriveLogin.open(platform, binding)
    await target.connect()
    if (platform === 'ctfile') assert.equal(target.uploadSpace(), '89')
    const response = state.reply
    const previous = state.calls.length
    state.reply = async req => { await store.forget(platform, b); return response(req) }
    await assert.rejects(target.list('0'), undefined, platform)
    await assert.rejects(target.identify())
    await assert.rejects(DriveLogin.open(platform, binding))
    assert.equal(target.uploadSpace(), '')
    assert.deepEqual(target.downloadHeaders('https://download.quark.cn/file'), {})
    assert.equal(state.calls.length, previous + 1, platform)
    assert.equal(state.reads, 0)
  }
})

test('Baidu list fallback stays on the destination, also when the active profile is the web browser', async () => {
  const { store, state, add, DriveLogin } = await setup()
  await add('uc', 'source')
  const target = await add('baidu', 'B')
  await store.select('baidu', 'web')
  const binding = store.bindCopy('baidu', target, 'uc')
  const drive = await DriveLogin.open('baidu', binding)
  state.reply = req => req.url.searchParams.has('start') ? { errno: -6 } : { errno: 0, list: [] }
  assert.deepEqual(await drive.list('0'), [])
  assert.deepEqual(state.calls.map(req => req.headers.Cookie), ['BDUSS=B', 'BDUSS=B'])
  assert.equal(state.calls[1].url.searchParams.get('page'), '1')
  assert.equal(state.reads, 0)
  assert.equal(store.legacy('baidu'), true)
  await store.forget('baidu', target)
  await assert.rejects(drive.verifyDestination('0', ''))
  await assert.rejects(drive.list('0'))
  assert.equal(state.calls.length, 2)
})

test('folder creation by the upload adapters never uses another account or accepts a forged binding', async () => {
  for (const platform of ['quark', 'pan115', 'ctfile', 'lanzou']) {
    const { store, state, binding, b, CookieDrive, WebDisk, Personal } = await copyDrive(platform)
    const cookie = auth(platform, '222').access
    const open = (pin, handle) => platform === 'quark' ? new Personal(platform, undefined, pin, handle) :
      platform === 'pan115' ? new CookieDrive(platform, pin, handle) : new WebDisk(platform, pin, handle)
    assert.throws(() => open(auth(platform, '111').access, binding))
    assert.throws(() => open(cookie, { ...binding }))
    const drive = open(cookie, binding)
    await drive.connect()
    const create = () => platform === 'quark' ? drive.writeName('0', 'folder') :
      platform === 'pan115' ? drive.createUploadFolder('0', 'folder') : drive.createFolder('0', 'folder')
    state.reply = () => ({ status: 200, code: 200, state: true, cid: '56', folder_id: 'd56', zt: 1, text: '56' })
    if (platform === 'quark') state.reply = () => ({ status: 200, code: 0, data: { fid: '56' } })
    await create()
    const sent = state.calls.at(-1)
    if (platform === 'ctfile') {
      assert.equal(sent.headers.Authorization, 'Bearer issued-222')
      assert.equal(JSON.parse(sent.body).workspace_id, '89')
    } else assert.equal(sent.headers.Cookie, cookie)
    const requests = state.calls.length
    await store.forget(platform, b)
    await assert.rejects(create())
    assert.equal(state.calls.length, requests)
    assert.equal(state.reads, 0)
  }
})

test('the copy picker lists each verified recipient separately and binds directory, submit and create to one target',async()=>{
  const {store,state,DriveLogin,a,b,add}=await copyDrive('quark')
  const second=await add('uc','333','333')
  const definition=read('cloud/copy/CopyDestination.ets')
    .split('  build() {')[0].replace(/@Component\s+struct CopyDestination/,'class CopyDestination')
    .replaceAll('@State ','')+'}'
  const alerts=[],writes=[]
  class Source { constructor(...args){this.target=args.at(-1)} }
  const queue={supports:()=>true,async copy(_,platform,dir,files,workspace,binding){
    assert.equal(files[0].target,binding)
    assert.equal(store.verifyCopy(binding,'222'),true)
    writes.push([platform,dir,binding.ownerId])
    return files.length
  }}
  const Picker=new Function('AccountStore','DriveLogin','providers','UploadQueue','Queue','DriveCopy','CopyTree','touchFeedback',
    stripTypeScriptTypes(definition,{mode:'transform'})+';return CopyDestination')(store,DriveLogin,
      [{id:'quark',label:'Quark'},{id:'uc',label:'UC'}],queue,{options:()=>({wifi:true})},Source,Source,()=>{})
  const picker=Object.assign(new Picker(),{platform:'quark',parent:'0',selection:[{folder:true}],
    getUIContext:()=>({getHostContext:()=>({}),getPromptAction:()=>({showToast:({message})=>alerts.push(message)})})})
  picker.aboutToAppear()
  assert.deepEqual(picker.entries.map(row=>row.id),[b,second])
  await picker.choose(picker.entries[0])
  assert.equal(picker.browsing,true)
  await picker.owner.connect()
  await picker.owner.list('0')
  await picker.verify(picker.owner)
  await picker.submit('0')
  assert.deepEqual(writes,[['quark','0',b]])
  assert.equal(store.ownerId('quark'),a)
  assert.ok(state.calls.every(req=>req.headers.Cookie.includes('222')))
  await store.forget('quark',b)
  await assert.rejects(picker.verify(picker.owner))
  await picker.submit('0')
  assert.equal(writes.length,1)
  assert.ok(alerts.length)
  assert.equal(store.ownerId('quark'),a)
  picker.aboutToDisappear()
})

test('copy destination cannot create folders in shared or read-only CTFile workspaces', async () => {
  for (const work of [{ owner_id: '999', can_write: true }, { read_only: true }, { can_write: false }]) {
    const { state, binding, DriveLogin } = await copyDrive('ctfile')
    const reply = state.reply
    state.reply = req => req.url.pathname.endsWith('/workspace/manage/list') ?
      { code: 200, workspaces: [{ id: '89', owner_id: '222', ...work }] } : reply(req)
    const target = await DriveLogin.open('ctfile', binding)
    await target.connect()
    assert.equal(target.uploadSpace(), '')
    await assert.rejects(target.writeName('0', 'example'), /space/)
    assert.ok(!state.calls.some(req => req.url.pathname.endsWith('/create-folder')))
    target.close()
  }
})

test('share copy may start from a public link but cannot grant source account access or write to the same drive', async () => {
  const { store, add } = await setup()
  const dst = await add('quark', 'target')
  assert.equal(store.ownerId('uc'), '')
  assert.deepEqual(store.copyRows('quark','uc'), [])
  assert.deepEqual(store.copyRows('quark','uc',true).map(row => row.id), [dst])
  assert.deepEqual(store.copyRows('quark','quark',true), [])
  assert.throws(() => store.bindCopy('quark',dst,'quark',true))
  assert.throws(() => store.bindCopy('quark',dst,'github',true))
  const binding = store.bindCopy('quark',dst,'uc',true)
  assert.equal(binding.valid(), true)
  assert.equal(store.verifyCopy(binding,'id-target',true), false)
  assert.throws(() => store.copyLogin(binding,'uc'))
  await add('uc','source')
  assert.equal(binding.valid(), false)
  const again = store.bindCopy('quark',dst,'uc',true)
  await store.expire('quark')
  assert.equal(again.valid(), false)
})
