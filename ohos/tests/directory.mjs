import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { filterFiles } from '../entry/src/main/ets/cloud/Files.ts'

const src = ['DirectoryTrail.ets', 'DirectoryRows.ets'].map(n =>
  readFileSync(new URL('../entry/src/main/ets/cloud/' + n, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
let now = 200000
const { DirectoryTrail, DirectoryRows } = new Function('Date', stripTypeScriptTypes(src, {mode:'transform'}) +
  '\nreturn { DirectoryTrail, DirectoryRows }')({now: () => now})
const dir = id => ({ folder: true, name: id, id })
const grant = () => ({ calls: 0, cancel() { this.calls++ } })
const good = () => true

const files = names => names.map((name,index)=>({name,id:String(index),folder:false,bytes:0,download:''}))
const namesOf = rows => rows.map(row=>row.name)

test('name fallback uses Chinese collation even under a non-Chinese system locale',()=>{
  const rows=files(['资料.txt','假期.txt','阿里.txt','工作.txt','北京.txt'])
  const expected=['阿里.txt','北京.txt','工作.txt','假期.txt','资料.txt']
  assert.deepEqual(namesOf(filterFiles(rows,'','名称',false)),expected)
  assert.deepEqual(namesOf(filterFiles(rows,'','名称',true)),expected.toReversed())
  // Mixing binary comparisons for Latin pairs with locale comparisons for
  // pairs containing Han produces a cycle when punctuation or emoji is present.
  for(const mixed of [['A','😀','中文'],['10','１s','2']]){
    const permutations=[mixed,[mixed[1],mixed[2],mixed[0]],[mixed[2],mixed[0],mixed[1]]]
    const sorted=permutations.map(list=>namesOf(filterFiles(files(list),'','名称',false)))
    assert.deepEqual(sorted[0],sorted[1])
    assert.deepEqual(sorted[0],sorted[2])
  }
})

test('folder priority and stable equivalent names survive case folding, zero padding and very long multi-part numbers',()=>{
  const huge='1'+'0'.repeat(310)
  const rows=files(['S02E01.mkv','s01e02.MKV','S01E1.mkv','s1e001.MKV','S01E10.mkv',
    'S1E'+huge+'.mkv','S1E'+'9'.repeat(310)+'.mkv','S2E000','S0002E0'])
  rows.push(dir('folder10'),dir('folder2'))
  const before=namesOf(rows)
  const sorted=reverse=>namesOf(filterFiles(rows,'','名称',reverse))
  assert.deepEqual(sorted(false),[10,9,2,3,1,4,6,5,7,8,0].map(i=>before[i]))
  assert.deepEqual(sorted(true),[9,10,0,7,8,5,6,4,1,2,3].map(i=>before[i]))
  assert.deepEqual(namesOf(rows),before)
})

test('Chinese episode numbers sort as entire numbers across seasons and scripts',()=>{
  const rows=files(['第十季第一集','第一季第一百零二集','第一季第十二集','第一季第 〇二 集',
    '第两季第一集','第一季第一集','第一季第10集'])
  const expected=['第一季第一集','第一季第 〇二 集','第一季第10集','第一季第十二集','第一季第一百零二集','第两季第一集','第十季第一集']
  assert.deepEqual(namesOf(filterFiles(rows,'','名称',false)),expected)
  assert.deepEqual(namesOf(filterFiles(rows,'','名称',true)),expected.toReversed())
})

test('pinyin compares whole phrases alongside Latin text, preserving punctuation and unmapped characters',()=>{
  const values=new Map(Object.entries({报告:'bao gao',重庆:'chong qing',重慶:'chong qing',音乐:'yin yue',
    音樂:'yin yue',银行:'yin hang',阿波:'a bo',安康:'an kang',安宁:'an ning',阿姨:'a yi',
    文件第:'wen jian di',集:'ji',同:'tong',童:'tong',完:'wan'}))
  const pinyin=text=>values.get(text)??text
  const sorted=names=>namesOf(filterFiles(files(names),'','名称',false,pinyin))
  assert.deepEqual(sorted(['安宁','阿姨','阿波','安康']),['阿波','安康','安宁','阿姨'])
  assert.deepEqual(sorted(['BAOGAO10.txt','报告02.txt','报告12.txt','baogao1.txt']),
    ['baogao1.txt','报告02.txt','BAOGAO10.txt','报告12.txt'])
  for(const [left,right] of [['重庆02.mp4','chongqing2.mp4'],['重慶02.mp4','chongqing2.mp4'],
    ['音乐10.mp3','yinyue10.mp3'],['音樂10.mp3','yinyue10.mp3'],['银行01.pdf','yinhang1.pdf'],
    ['文件第十二集.MKV','wenjiandi12ji.mkv'],['同01集.mp4','童1集.mp4'],
    ['😀重庆-报告2（完）.mkv','😀chongqing-baogao02（wan）.mkv'],['报告\u{2ee5d}2.txt','baogao\u{2ee5d}02.txt']]){
    assert.deepEqual(sorted([left,right]),[left,right])
    assert.deepEqual(sorted([right,left]),[right,left])
  }
})

test('pinyin is lazy, cached for the directory rows and invalidated on rename',()=>{
  const calls=[]
  const rows=files(['北京','重庆','报告','ASCII'])
  rows.forEach((row,i)=>row.modified=i+1)
  const convert=text=>{calls.push(text);return text}
  filterFiles(rows,'','时间',false,convert)
  assert.deepEqual(calls,[])
  filterFiles(rows,'','名称',false,convert)
  filterFiles(rows,'','名称',true,convert)
  assert.deepEqual(calls.sort(),['北京','重庆','报告'].sort())
  rows[1].name='广州'
  filterFiles(rows,'','名称',false,convert)
  assert.equal(calls.length,4)
  assert.equal(calls.at(-1),'广州')
})

test('the native name adapter initializes once and has a local fallback if a transliterator is unavailable',()=>{
  const source=readFileSync(new URL('../entry/src/main/ets/cloud/NameTransliterator.ets',import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const load=new Function('i18n',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn namePinyin')
  for(const available of [0,1,2]){
    const ids=[]
    const convert=load({Transliterator:{getInstance(id){
      ids.push(id)
      if(ids.length!==available)throw Error('not installed')
      return {transform:han=>han==='报告'?'bao gao':han}
    }}})
    assert.deepEqual(ids,[])
    const sorted=filterFiles(files(['报告01','baogao2']),'','名称',false,convert)
    if(available)assert.deepEqual(namesOf(sorted),['报告01','baogao2'])
    assert.equal(convert('报告'),available?'bao gao':'报告')
    assert.deepEqual(ids,['Hant-Hans;Han-Latin;Latin-ASCII','Any-Latn;Latin-Ascii'].slice(0,available||2))
  }
})

test('breadcrumb jump restores that parent and offset, disposing intervening grants exactly once', () => {
  const h = new DirectoryTrail()
  const a = grant(), b = grant(), c = grant()
  const root = [dir('A'), dir('B')]
  h.remember([], root, 120, a, good)
  h.remember([dir('A')], [dir('B')], 55, b, good)
  h.remember([dir('A'),dir('B')], [dir('C')], 27, c, good)
  root.splice(0)
  const snapshot = h.take([])
  assert.equal(snapshot.offset, 120)
  assert.deepEqual(snapshot.rows, [dir('A'),dir('B')])
  assert.equal(snapshot.session, a)
  assert.equal(h.take([]), undefined)
  h.clear()
  assert.deepEqual([a.calls,b.calls,c.calls], [0,1,1])
})

test('back cache rejects another path, account, stale grants and invalidated ancestors', () => {
  const h = new DirectoryTrail()
  const a = grant(), b = grant(), c = grant(), d = grant()
  h.remember([dir('A')], [], 1, a, good)
  assert.equal(h.take([dir('B')]), undefined)
  let same = true
  h.remember([], [dir('private')], 0, b, () => same)
  same = false
  assert.equal(h.take([]), undefined)
  h.remember([], [], 0, c, good)
  now += 90000
  assert.equal(h.take([]), undefined)
  h.remember([], [], 0, d, good)
  h.clear()
  assert.equal(h.take([]), undefined)
  assert.deepEqual([a.calls,b.calls,c.calls,d.calls], [1,1,1,1])
})

test('deep navigation and very large folders keep a bounded in-memory back stack', () => {
  const h = new DirectoryTrail()
  const grants = Array.from({ length: 10 }, grant)
  const path = []
  for (let i = 0; i < 10; i++) {
    h.remember(path, [dir(String(i))], i, grants[i], good)
    path.push(dir(String(i)))
  }
  assert.deepEqual(grants.map(g => g.calls), [1,1,0,0,0,0,0,0,0,0])
  h.remember(path, Array(10001).fill(dir('big')), 0, undefined, good)
  assert.equal(h.take(path), undefined)
  assert.ok(grants.every(g => g.calls === 1))
})

test('lazy list refresh swaps the target of an unchanged row and detaches a removed listener', () => {
  const rows = new DirectoryRows()
  let calls = 0
  const listener = { onDataReloaded() { calls++ } }
  rows.registerDataChangeListener(listener)
  rows.registerDataChangeListener(listener)
  rows.replace([{ ...dir('same'), grant: 'old' }])
  const first = rows.key(0)
  rows.replace([{ ...dir('same'), grant: 'new' }])
  assert.equal(calls, 2)
  assert.equal(rows.totalCount(), 1)
  assert.equal(rows.getData(0).grant, 'new')
  assert.notEqual(first, rows.key(0))
  assert.ok(!rows.key(0).includes('new'))
  rows.unregisterDataChangeListener(listener)
  rows.replace([])
  assert.equal(calls, 2)
  assert.equal(rows.totalCount(), 0)
})

test('animating the old folder out freezes its list, including while the next folder loads',()=>{
  const code=readFileSync(new URL('../entry/src/main/ets/cloud/DirectoryList.ets',import.meta.url),'utf8')
  const changed=code.match(/^  private changed\(\): void \{[\s\S]*?\n  }/m)[0]
  const View=new Function(stripTypeScriptTypes('class View {\n'+changed+'\n}',{mode:'transform'})+'\nreturn View')()
  let stamp=1
  const view=key=>Object.assign(new View(),{current:()=>key===stamp,data:new DirectoryRows()})
  const paged=Object.assign(view(1),{drive:false,platform:'lanzou'})
  const first=dir('first')
  paged.rows=[first]
  paged.changed()
  const old=paged.data.key(0)
  paged.rows=[first,dir('last')]
  paged.changed()
  assert.equal(paged.data.key(0),old)
  paged.rows=[dir('earlier'),first,dir('last')]
  paged.changed()
  assert.notEqual(paged.data.key(0),old)
  const reordered=paged.data.key(0)
  paged.rows=[{...paged.rows[0],grant:'new'},first,paged.rows[2],dir('other')]
  paged.changed()
  assert.notEqual(paged.data.key(0),reordered)
  const parent=view(1)
  parent.rows=[dir('original')]
  parent.changed()
  const key=parent.data.key(0)
  ++stamp
  const child=view(2)
  for (const next of [[],[dir('child')]]) {
    for (const page of [parent,child]) {page.rows=next;page.changed()}
    assert.equal(parent.data.getData(0).id,'original')
    assert.equal(parent.data.key(0),key)
    assert.equal(parent.empty,false)
    assert.equal(child.empty,next.length===0)
    assert.equal(child.data.totalCount(),next.length)
  }
  ++stamp
  const restored=view(3)
  restored.rows=child.rows=[dir('original')]
  restored.changed()
  child.changed()
  assert.equal(child.data.getData(0).id,'child')
  assert.equal(restored.data.getData(0).id,'original')
})

test('date uses the selected direction for missing dates while ties keep source order', () => {
  const original = ['第10集','第2集','第5集']
  const valid = files(original).map(row => ({ ...row, modified: 12000 }))
  const missing = files(['E10','E2','E5'])
  const rows = [...missing, ...valid]
  const unnecessary = () => assert.fail('valid dates and equal sizes need no pinyin')
  for (const desc of [false,true]) {
    assert.deepEqual(namesOf(filterFiles(rows, '', '时间', desc, unnecessary)),
      [...original, ...(desc ? ['E10','E5','E2'] : ['E2','E5','E10'])])
    assert.deepEqual(namesOf(filterFiles(rows, '', '大小', desc, unnecessary)), namesOf(rows))
  }
})

function nativeMenus(version, supported = true) {
  const load = file => readFileSync(new URL('../entry/src/main/ets/' + file + '.ets', import.meta.url), 'utf8')
  const controls = load('cloud/FileControls')
  const material = load('core/SystemMaterial').replace(/^import .*$/gm, '')
  const code = (material + '\n' + controls.match(/^export function fileMenuOptions\([^]*?^\}/m)[0])
    .replace(/^export /gm, '')
  const sdk = { sdkApiVersion: version }
  if (version >= 26) sdk.apiAvailable = target => target === '26.0.0'
  const ui = {
    ImmersiveStyle: { THICK: 3, ULTRA_THICK: 4 },
    isImmersiveMaterialSupported() {
      if (supported instanceof Error) throw supported
      return supported
    },
    ImmersiveMaterial: class { constructor(options) { Object.assign(this, options) } }
  }
  return new Function('MenuPreviewMode', 'Placement', 'HapticFeedbackMode', 'fileMaterial', '$r', 'deviceInfo', 'uiMaterial',
    stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn { fileMenuOptions, longPressMenu, sheetMaterial }')(
    { IMAGE: 1 }, { BottomLeft: 2 }, { AUTO: 0 }, () => ({ radius: 18, color: 'app.color.files_glass' }), k => k, sdk, version >= 26 ? ui : undefined)
}

test('long press previews the touched native row without executing a detached builder', () => {
  for (const version of [18, 26]) {
    const { fileMenuOptions } = nativeMenus(version)
    const menu = fileMenuOptions(() => { throw new Error('no render owner') })
    assert.equal(menu.preview, 1)
    assert.equal(menu.placement, 2)
    assert.equal(menu.hapticFeedbackMode, 0)
    assert.deepEqual(menu.previewAnimationOptions.scale, [0.94, 1])
    assert.notEqual(fileMenuOptions(), menu)
  }
})

test('supported context menus use interactive system light with no custom background painted over it', () => {
  const { fileMenuOptions, longPressMenu, sheetMaterial } = nativeMenus(26)
  const menu = fileMenuOptions()
  assert.equal(menu.systemMaterial.style, 3)
  assert.equal(menu.systemMaterial.interactive, true)
  assert.ok(menu.systemMaterial.lightEffect)
  assert.equal(menu.backgroundEffect, undefined)
  assert.equal(menu.backgroundColor, undefined)
  assert.equal(longPressMenu().placement, undefined)
  assert.equal(longPressMenu(7).placement, 7)
  assert.equal(longPressMenu().systemMaterial, menu.systemMaterial)
  assert.equal(sheetMaterial().style, 4)
  assert.equal(sheetMaterial(), sheetMaterial())
})

test('file menus keep their original tint and blur on older or unsupported devices', () => {
  for (const menus of [nativeMenus(18), nativeMenus(25), nativeMenus(26, false), nativeMenus(26, new Error('unavailable'))]) {
    const menu = menus.fileMenuOptions()
    assert.equal(menu.systemMaterial, undefined)
    assert.equal(menu.backgroundColor, 'app.color.files_glass')
    assert.equal(menu.backgroundEffect.radius, 18)
    assert.equal(menus.sheetMaterial(), undefined)
    assert.equal(menus.longPressMenu().systemMaterial, undefined)
  }
})
