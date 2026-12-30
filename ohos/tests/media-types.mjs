import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const fn = (path, name) => read(path).match(new RegExp('^(?:async )?function ' + name + '\\([^]*?\\n\\}', 'm'))[0]
const method = (path, name) => read(path).match(new RegExp('^  (?:private )?(?:async )?' + name + '\\([^]*?\\n  \\}', 'm'))[0]
const source = [
  read('media/MediaFormat.ts'), read('core/Links.ts'), read('cloud/Files.ts'), read('cloud/DirectorySearchModel.ts'),
  fn('cloud/FileIcons.ets', 'fileIcon'), fn('transfers/TransferModel.ts', 'isMedia'),
  fn('media/OnlineReader.ets', 'previewError'), fn('media/Preview.ets', 'online'),
  'class Preview {', ...['aboutToAppear', 'openOffice', 'loadFailure', 'save'].map(name => method('media/Preview.ets', name)), '}'
].join('\n')
const api = new Function('$r', 'filePreview', 'displayUri',
  stripTypeScriptTypes(source, {mode:'transform'}) +
  '\nreturn {kind, isMedia, mimeOf, extension, officeFormat, fileIcon, matchesDirectory, directoryTypes, Preview}')
const {kind, isMedia, mimeOf, extension, officeFormat, fileIcon, matchesDirectory, directoryTypes} = api(String)

// HarmonyOS UTD pre-defined types. These are dispatch hints, not promises
// that a particular device has a decoder or an Office preview provider.
const documents = [
  ['xlsm', 'application/vnd.ms-excel.sheet.macroEnabled.12', 'excel'],
  ['xlsb', 'application/vnd.ms-excel.sheet.binary.macroEnabled.12', 'excel'],
  ['ods', 'application/vnd.oasis.opendocument.spreadsheet', 'excel'],
  ['odt', 'application/vnd.oasis.opendocument.text', 'word'],
  ['odp', 'application/vnd.oasis.opendocument.presentation', 'ppt'],
  ['rtf', 'text/rtf', 'word']
]

test('file taps, search, icons and downloaded files agree for WMV and Office candidates',()=>{
  for (const [ext,mime,icon] of [...documents,['wmv','video/x-ms-wmv','video']]) {
    const name = '网盘 #02.副本.' + ext.toUpperCase()
    const video = ext === 'wmv'
    const row = {name,folder:false}
    assert.equal(kind(name),video?'media':'preview',ext)
    assert.equal(isMedia(name),video,ext)
    assert.equal(officeFormat(ext),!video,ext)
    assert.equal(fileIcon(name),'app.media.ic_light_'+icon,ext)
    assert.equal(mimeOf(extension(name,'https://example.invalid/ticket.zip?name=wrong.mp4')),mime,ext)
    assert.deepEqual(directoryTypes.slice(1).filter(type=>matchesDirectory(row,'副本',type)),[video?'视频':'文档'],ext)
    assert.equal(matchesDirectory({...row,folder:true},'副本','文件夹'),true)
    assert.equal(kind(name+'.zip'),'file',ext)
  }
})

test('the system preview capability decides whether Office can open, otherwise downloading stays explicit',async()=>{
  for (const [ext,mime] of documents) {
    for (const allowed of [false,true]) {
      const actions = []
      const {Preview}=api(String,{
        canPreview:async (_,uri)=>{actions.push(['check',uri]);return allowed},
        openPreview:async (_,options)=>actions.push(['open',options.mimeType])
      },path=>path)
      const path='/cache/preview.'+ext
      const view=Object.assign(new Preview(),{
        title:'文档.'+ext,url:'https://example.invalid/ticket',cloud:true,foreground:true,
        context:()=>({}), valid:()=>true, canDownload:true, watchOffice(){}, receipt:{},
        onOriginal:async ()=>{actions.push(['download'])}
      })
      view.aboutToAppear()
      assert.equal(view.office,true)
      try { await view.openOffice(path) } catch (err) { view.loadFailure(err.message) }
      if (allowed) {
        assert.deepEqual(actions,[['check',path],['open',mime]])
      } else {
        assert.deepEqual(actions,[['check',path]])
        assert.equal(view.nextAction,'save')
        await view.save(false)
        assert.deepEqual(actions,[['check',path],['download']])
      }
    }
  }
})

test('a failed WMV player can still request the original, and completed files can open in another app',async()=>{
  const actions=[]
  const build=new Function('isMedia','mimeOf','extension','Queue','openOutside',stripTypeScriptTypes([
    'class Player {',method('media/MediaPanel.ets','saveOriginal'),'}',
    'class Transfer {',method('transfers/TransferPanel.ets','open'),'}'
  ].join('\n'),{mode:'transform'})+'\nreturn {Player,Transfer}')
  const {Player,Transfer}=build(isMedia,mimeOf,extension,{verify:()=>true,path:()=>'/local/item'},
    async (_,path,mime)=>actions.push(['external',path,mime]))
  const player=Object.assign(new Player(),{
    currentIndex:-1,cloud:true,originalTasks:[],error:'无法准备媒体',ready:false,authorized:()=>true,
    onOriginal:async index=>{actions.push(['download',index]);return true}
  })
  await player.saveOriginal()
  await player.saveOriginal()
  const transfer=Object.assign(new Transfer(),{
    loginRevision:0,getUIContext:()=>({getHostContext:()=>({})}),
    onPlay:(_,name)=>actions.push(['player',name]),onPreview:(_,name)=>actions.push(['preview',name])
  })
  for (const name of ['录像.WMV','录音.AMR','表格.XLSB']) {
    await transfer.open({name},false)
    await transfer.open({name},true)
  }
  assert.deepEqual(actions,[
    ['download',-1],['player','录像.WMV'],['external','/local/item','video/x-ms-wmv'],
    ['player','录音.AMR'],['external','/local/item','audio/amr'],
    ['preview','表格.XLSB'],['external','/local/item','application/vnd.ms-excel.sheet.binary.macroEnabled.12']
  ])
})

test('unknown suffixes do not become preview actions, and playlist manifests stay out of partial playback',()=>{
  for (const name of ['x.constructor','x.__proto__','x.wmv.tmp','x.ods.hap','report.xlsm.exe','zip']) {
    assert.equal(kind(name),'file',name)
    assert.equal(isMedia(name),false)
    assert.equal(mimeOf(extension(name,'')),'application/octet-stream')
  }
  assert.equal(isMedia('live.m3u8'),false)
  assert.equal(kind('live.m3u8'),'media')
  assert.equal(kind('clip.ts'),'media')
  assert.equal(kind('notes.md.zip'),'preview')
})
