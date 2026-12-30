import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { loadDrive } from './support/drive.mjs'

const {uploadLocation,uploadTrail}=loadDrive(['uploads/UploadLocation.ts'],['uploadLocation','uploadTrail'])
const folder=(id,name,extra={})=>({id,name,folder:true,bytes:0,download:'',...extra})

test('a Baidu destination is reopened only after checking every live folder ID and not just its pathname',async()=>{
  const parent=folder('/Notes','Notes',{grant:'394'})
  const child=folder('/Notes/new','new',{grant:'495'})
  const original=[parent,child]
  const target=uploadLocation('baidu','account',child.id,'495',original)
  assert.ok(target)
  assert.equal(uploadLocation('baidu','account',child.id,'394',original),undefined)
  assert.equal(uploadLocation('baidu','account',child.id,'495',[{...parent,grant:''},child]),undefined)
  const fresh={...child,modified:999}
  const path=await uploadTrail(target,async id=>id==='0'?[parent]:[fresh],()=>true)
  assert.equal(path[1],fresh)
  for(const rows of [[{...parent,grant:'445'}],[parent,parent],[{...parent,folder:false}],[],[{...parent,readOnly:true}]]){
    const calls=[]
    await assert.rejects(uploadTrail(target,async id=>{calls.push(id);return rows},()=>true),/变化/)
    assert.deepEqual(calls,['0'])
  }
  let valid=true
  const reads=[]
  await assert.rejects(uploadTrail(target,async id=>{reads.push(id);valid=false;return [parent]},()=>valid),/账号/)
  assert.deepEqual(reads,['0'])
})

test('Aliyun implicit and explicit upload roots remain bound to the same space',async()=>{
  const first=folder('1:root','资源库',{space:true,spaceId:'1:root'})
  const other=folder('2:root','备份盘',{space:true,spaceId:'2:root'})
  const dir=folder('1:456','X',{spaceId:first.id})
  const look=async parent=>parent==='@spaces'?[other,first]:[dir]
  for(const path of [[first,dir],[dir]]){
    const target=uploadLocation('aliyun','owner',dir.id,'',path)
    assert.deepEqual(await uploadTrail(target,look,()=>true),[first,dir])
    await assert.rejects(uploadTrail(target,async()=>[other],()=>true))
    await assert.rejects(uploadTrail(target,async()=>[{...first,readOnly:true}],()=>true))
  }
  const root=uploadLocation('aliyun','owner',first.id,'',[])
  assert.deepEqual(await uploadTrail(root,look,()=>true),[first])
  assert.equal(uploadLocation('aliyun','owner',dir.id,'',[other,dir]),undefined)
  assert.equal(uploadLocation('aliyun','owner',dir.id,'',[]),undefined)
})

test('CTFile needs the exact workspace, other personal roots never require a guessed server ID',async()=>{
  const item=folder('d13','work',{spaceId:'6'})
  const target=uploadLocation('ctfile','account','d13','6',[item])
  assert.equal(target.workspace,'6')
  assert.equal(uploadLocation('ctfile','account','d13','7',[item]),undefined)
  assert.equal(uploadLocation('ctfile','account','0','',[]),undefined)
  await assert.rejects(uploadTrail(target,async()=>[{...item,spaceId:'7'}],()=>true))
  assert.deepEqual(await uploadTrail(target,async()=>[item],()=>true),[item])
  for(const platform of ['quark','uc','pikpak','wopan','baidu','c139','xunlei','pan115','lanzou','pan123',
    'tianyi','weiyun','ilanzou','feijipan','guangya']){
    const root=uploadLocation(platform,'owner','0','',[])
    assert.deepEqual(await uploadTrail(root,async()=>assert.fail('unnecessary directory request'),()=>true),[])
    assert.equal(uploadLocation(platform,'','0','',[]),undefined)
  }
})

test('opening from the transfer list checks the target again after connecting and every ancestor lookup',async()=>{
  const source=readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const body=source.match(/^  private async openUpload\([^]*?^  }/m)[0]
  const code=stripTypeScriptTypes('class View {\n'+body+'\n}',{mode:'transform'})
  const directory=folder('d54','Files',{spaceId:'15'})
  for(const mode of ['ok','switch','removed','wrong-space','changed','left']){
    const events=[]
    const target=uploadLocation('ctfile','owner',directory.id,'15',[directory])
    let present=true,selected=true
    const q={location:id=>present&&id==='task'?target:undefined}
    const View=new Function('UploadQueue','uploadTrail',code+';return View')(q,uploadTrail)
    const account={
      async connect(_quota,space){assert.equal(space,'15');if(mode==='switch')selected=false},
      readWorkspace(){return mode==='wrong-space'?'16':'15'},
      async list(id){
        assert.equal(id,'0')
        if(mode==='left')view.disposed=true
        if(mode==='removed')present=false
        return [mode==='changed'?{...directory,name:'Other'}:directory]
      }
    }
    const view=Object.assign(new View(),{account,driveRead:1,uploadId:'task',link:{platform:'ctfile'},
      accountInfo:()=>'',toast:()=>events.push('error'),onClose:()=>events.push('exit'),
      async loadDrive(path){assert.equal(this.busy,false);events.push(path)}})
    await view.openUpload(account,()=>selected)
    assert.deepEqual(events,mode==='ok'?[[directory]]:mode==='left'?[]:['error','exit'])
    assert.equal(view.uploadId,'')
  }
})
