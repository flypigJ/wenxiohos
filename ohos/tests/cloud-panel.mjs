import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code = readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets', import.meta.url), 'utf8')
const method = name => {
  const head = code.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(head >= 0, name)
  return code.slice(head, code.indexOf('\n  }', head) + 4)
}
function panel() {
  const names = ['showWeb','mutate','expired','loadDrive','loginContext','parent','closeSheet','clearSelection','clearFavorites','continueExpiry','restorePath']
  const owner = { close() {}, async list() { throw new Error('expired') } }
  const events = []
  const store = {
    ownerId: () => 'fixture-owner',
    expire: async () => events.push('expire'),
    prepareLogin: async () => events.push('login')
  }
  const source = 'class Panel {\n' + names.map(method).join('\n') + '\n}'
  const Panel = new Function('AccountStore','DriveLogin','touchFeedback','Presence','webview',
    stripTypeScriptTypes(source, {mode:'transform'})+'; return Panel')(store,
      {expired: e => e.message === 'expired'},()=>{},{Check:'check'}, { WebviewController:class{} })
  const model = Object.assign(new Panel(),{
    link:{platform:'quark'}, owner, account:owner, drive:true, info:'ready', pending:false, web:false,
    driveRead:0, webRevision:0, busy:false, disposed:false, stack:[{id:'here'}], items:[{id:'old'}], error:'',
    history:{clear(){}}, stopSearch(){}, onPresence(){}, capacity(){}, toast(){}, failure(e){ throw e }
  })
  return { model, events, store, owner }
}

test('a login expiry on the post-mutation listing cannot strand a signed-out drive',async () => {
  const {model, events} = panel()
  await model.mutate(async ()=>events.push('write'),'done')
  assert.deepEqual(events,['write','expire','login'])
  assert.equal(model.web,true)
  assert.equal(model.pending,false)
  assert.equal(model.account,undefined)
  assert.equal(model.drive,false)
  assert.deepEqual(model.resumeStack,[{id:'here'}])
})

test('failure to prepare the isolated browser leaves a retryable login surface',async () => {
  const {model, store} = panel()
  store.prepareLogin = async () => { throw new Error('locked') }
  await model.loadDrive([])
  assert.equal(model.web,false)
  assert.equal(model.drive,false)
  assert.equal(model.account,undefined)
  assert.equal(model.busy,false)
  assert.match(model.error,/登录/)
})

test('a background expiry waits for the active operation and resumes login exactly once', async () => {
  const {model, events, owner} = panel()
  model.pending = true
  await model.loadDrive([],true)
  assert.equal(model.account,owner)
  assert.deepEqual(events,[])
  model.pending = false
  model.continueExpiry()
  model.continueExpiry()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(events,['expire','login'])
  assert.equal(model.web,true)
})

test('re-login rebuilds a family path from fresh roots and refuses missing or reclassified spaces', async () => {
  for(const mode of ['live','removed','changed']) {
    const {model, owner} = panel()
    model.stack=[]
    model.items=[{id:'personal'}]
    const space={id:'@tianyi:1',space:true,name:'家庭',readOnly:true,spaceId:'@tianyi:1',folder:true}
    const folder={id:'@tianyi:1:f',name:'周末',readOnly:true,spaceId:'@tianyi:1',folder:true}
    const requests=[]
    owner.list = async key => {
      requests.push(key)
      if (key==='@spaces') return mode==='removed'?[]:[{...space,token:'new'}]
      if (key===space.id) return [{...folder,readOnly:mode!=='changed',token:'new'}]
      if (key===folder.id) return [{id:'photo'}]
      throw new Error('unexpected path')
    }
    await model.restorePath(owner,[space,folder])
    if (mode==='live') {
      assert.deepEqual(requests,['@spaces',space.id,folder.id])
      assert.ok(model.stack.every(entry=>entry.token==='new'))
      assert.deepEqual(model.items,[{id:'photo'}])
    } else {
      assert.deepEqual(model.stack,[])
      assert.deepEqual(model.items,[{id:'personal'}])
      assert.ok(!requests.includes(folder.id))
    }
  }
})
