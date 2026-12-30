import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { backdropOf, cardSurface, cropOf, dragCrop, readBackdrop, wallFrame, zoomCrop } from '../entry/src/main/ets/core/Backdrop.ts'

test('opaque cards defer to live resources while translucent cards and editor drafts choose their own tint', () => {
  for (const dark of [false, true]) {
    const prefs = backdropOf()
    const solid = cardSurface({...prefs, material:2}, dark, true)
    assert.equal(solid.tint, '')
    assert.deepEqual([solid.light, solid.adjustable, solid.frosted], [false, false, false])
    const light = cardSurface(prefs, dark, false)
    assert.equal(light.tint, solid.tint)
    assert.equal(light.light, true)
    assert.equal(light.adjustable, false)
    const preview = cardSurface(prefs, dark, false, true)
    assert.equal(preview.tint, dark ? '#ff1C1C1E' : '#ffFFFFFF')
    const photo = cardSurface(prefs, dark, true)
    assert.equal(photo.adjustable, true)
    assert.notEqual(photo.tint, solid.tint)
    assert.equal(photo.tint, dark ? '#db1C1C1E' : '#dbFFFFFF')
    assert.equal(cardSurface(prefs, dark, true, true).tint, photo.tint)
    assert.equal(photo.light, light.light)
    const frost = cardSurface({...prefs, material:1}, dark, false)
    assert.equal(frost.tint, photo.tint)
    assert.deepEqual([frost.frosted, frost.light], [true, false])
    const opaque = cardSurface({...prefs, material:1, opacity:100}, dark, true)
    assert.deepEqual([opaque.frosted, opaque.tint], [false, ''])
  }
})

const image = (c, width = 1200, height = 900) =>
  ({ name: 'w-' + c.repeat(32) + '-' + width + 'x' + height + '.jpg', width, height })

test('preferences are bounded, normalize untrusted fields and never keep a picker location', () => {
  const a = image('a')
  const value = readBackdrop(JSON.stringify({
    day: { image: { ...a, uri: 'file://media/Photo/1' }, phone: { zoom: 8, x: -2 }, blur: 222 },
    night: { image: { ...a, name: '../' + a.name }, wide: { zoom: -3 }, brightness: -1 },
    material: 77, opacity: '10'
  }))
  assert.deepEqual(value.day.image, a)
  assert.equal(value.night.image, undefined)
  assert.deepEqual(value.day.phone, { zoom: 3, x: 0, y: 0.5 })
  assert.deepEqual(value.night.wide, cropOf())
  assert.deepEqual([value.day.blur, value.night.brightness, value.material, value.opacity], [40, 30, 0, 86])
  for (const bad of ['{','null','["invalid"]',' '.repeat(4100) + JSON.stringify(value)]) {
    assert.deepEqual(readBackdrop(bad), backdropOf())
  }
})

test('portrait, square and wide previews match the saved framing at every edge and zoom', () => {
  for (const [width, height] of [[364,814],[600,600],[814,364]]) {
    for (const photo of [image('a'),image('b',500,2000)]) {
      const crop = cropOf({ x: 0.4, y: 0.73, zoom: 1 })
      const initial = wallFrame(width,height,photo,crop)
      const zoom = zoomCrop(crop,initial,width,height,2.3)
      const large = wallFrame(width,height,photo,zoom)
      assert.ok(Math.abs((width / 2 - large.x) / (width / 2 - initial.x) - 2.3) < 1e-8)
      assert.ok(Math.abs((height / 2 - large.y) / (height / 2 - initial.y) - 2.3) < 1e-8)
      for (const shift of [-1e5, -10, 0, 70, 1e5]) {
        const moved = dragCrop(zoom,large,width,height,shift,-shift)
        const actual = wallFrame(width,height,photo,moved)
        const small = wallFrame(width/3,height/3,photo,moved)
        for (const key of ['x','y','width','height']) assert.ok(Math.abs(small[key]*3-actual[key]) < 1e-8)
        assert.ok(actual.x <= 0 && actual.y <= 0)
        assert.ok(actual.width + actual.x >= width - 1e-8 && actual.height + actual.y >= height - 1e-8)
      }
    }
  }
})

// Run the ArkUI lifecycle methods against a delayed account store and picker.
const read = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
test('live gradient follows the palette and preview renders the chosen day or night palette independently', () => {
  const source = read('core/BackdropLayer.ets').split('@Component')[0].replace(/^import .+$/gm, '').replace(/^export /gm, '')
  const light = new Function('$r', 'Color', 'GradientDirection',
    stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn cardLight')(key=>key, {Transparent:0}, {Right:1})
  assert.equal(light(false), undefined)
  const key = light(true).colors[0][0]
  assert.equal(key, 'app.color.card_light')
  for (const dark of [false,true]) {
    const palette = JSON.parse(read('../resources/' + (dark ? 'dark' : 'base') + '/element/color.json')).color
    const expected = palette.find(c => 'app.color.' + c.name === key).value
    assert.equal(light(true, dark).colors[0][0], expected)
    assert.notEqual(light(true, !dark).colors[0][0], expected)
  }
})

test('the initial frame knows the dark system mode before loading the first page', async () => {
  const source = read('entryability/EntryAbility.ets').replace(/^import .+$/gm, '').replace('export default class', 'class')
  const themes = new Map()
  const Entry = new Function('UIAbility', 'AppStorage', 'ConfigurationConstant', 'windowAppearance',
    stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn EntryAbility')(
    class {}, {setOrCreate:(key,value)=>themes.set(key,value)}, {ColorMode:{COLOR_MODE_DARK:1}}, {attach(){},theme(){}})
  const entry = new Entry()
  entry.context = {config:{colorMode:1}}
  await entry.onWindowStageCreate({getMainWindowSync:()=>({setWindowLayoutFullScreen(){},on(){}}),
    loadContent(){assert.equal(themes.get('nightMode'), true)}})
  entry.onConfigurationUpdate({colorMode:0})
  assert.equal(themes.get('nightMode'), false)
})

const editor = read('core/BackdropEditor.ets')
const index = read('pages/Index.ets')
const storage = read('core/Library.ets')
const between = (src, first, last) => {
  const start = src.indexOf(first)
  const end = src.indexOf(last, start + first.length)
  assert.ok(start >= 0 && end > start, first)
  return src.slice(start,end)
}
const code = [
  read('core/Backdrop.ts').replace(/^export /gm,''),
  'class Editor {',between(editor,'  aboutToAppear()', '  @Builder'), '}',
  'class Index {',between(index,'  private async start()', '  private reloadFavorites()'),
  between(index,'  private showBackground(', '  private night()'), '}',
  'class Library { constructor(ctx) { this.db = ctx.db }',
  between(storage,'  private write(', '  private codeKey('),
  between(storage,'  background()', '  driveLayout('), '}'
].join('\n')
const run = new Function('WallpaperFile','AccountStore','Queue','DriveCopy','touchFeedback','providers','readLayout',
  stripTypeScriptTypes(code, { mode:'transform' }) + '\nreturn { Index, Editor, Library }')

function fixture() {
  const previous = backdropOf({ day: { image: image('a') }, night: { image: image('b') } })
  const state = { stored: JSON.stringify(previous), removed: [], notices: [], selected: image('c'), active: true }
  const context = { db: {
    getSync: () => state.stored, hasSync: () => true, putSync: (_, data) => { state.stored = data },
    flushSync() { if (state.failWrite) { state.failWrite = false; throw Error('no space') } }
  } }
  const files = {
    choose: () => state.selected, uri: (_, file) => file.name, restore: (_, raw) => readBackdrop(raw),
    remove: (_, file) => state.removed.push(file.name)
  }
  const { Index,Editor,Library } = run(files, { init: () => new Promise(resolve => { state.finish = resolve }) },
    { init: async () => {} }, { cleanup: async () => {} }, () => {}, [], () => [])
  Library.prototype.driveLayout = () => ''
  const page = Object.assign(new Index(), {
    context: () => context, page: 'background', loginState: { reset() {} }, makeGroups() {}, reload() {},
    routes: { getAllPathName: () => state.active ? ['background'] : [] },
    toast: message => state.notices.push(message)
  })
  const started = page.start()
  const panel = Object.assign(new Editor(), {
    initial: page.backdrop, initialDark: false, decoded: new Map(), temporary: [], screenWidth: 365,
    previewWidth: 110, previewHeight: 250, closed: false,
    apply: draft => page.saveBackground(draft), close: () => panel.aboutToDisappear(),
    getUIContext: () => ({ getHostContext: () => context,
      getPromptAction: () => ({ showToast: ({ message }) => page.toast(message) }) })
  })
  panel.aboutToAppear()
  return { state, page, panel, previous, started }
}

test('opening during account startup and editing only wide framing or material retains both photos', async () => {
  const { state, panel, previous, started } = fixture()
  assert.deepEqual(panel.draft,previous)
  panel.screenWidth = 800
  panel.adjust({ x: 0, y: 1, zoom: 2 })
  panel.controls(67,1)
  state.finish()
  await started
  panel.save()
  const value = readBackdrop(state.stored)
  assert.deepEqual(value.day.wide,{ x:0, y:1, zoom:2 })
  assert.deepEqual(value.day.phone,previous.day.phone)
  assert.deepEqual(value.night,previous.night)
  assert.deepEqual([value.opacity,value.material],[67,1])
  assert.deepEqual(state.removed,[])
})

test('failed, still decoding and stale previews cannot erase the previous image even after switching modes', async () => {
  const { state, page, panel, previous } = fixture()
  state.finish()
  await panel.choose()
  const next = panel.source
  panel.select(true)
  panel.save()
  assert.match(state.notices.pop(),/等待浅色/)
  panel.imageResult(next,false)
  assert.equal(panel.failed,false)
  panel.save()
  assert.match(state.notices.pop(),/更换或移除浅色/)
  panel.select(false)
  assert.equal(panel.failed,true)
  panel.imageResult(next,true)
  state.active = false
  panel.save()
  state.active = true
  state.failWrite = true
  panel.save()
  assert.deepEqual(page.backdrop,previous)
  assert.deepEqual(readBackdrop(state.stored),previous)
  assert.deepEqual(state.removed,[])
  assert.equal(panel.closed,false)
  panel.save()
  assert.equal(readBackdrop(state.stored).day.image.name,next)
  assert.deepEqual(state.removed,[previous.day.image.name])
  assert.equal(panel.closed,true)
})

test('replacement, cancellation and a late picker result discard only uncommitted photos', async () => {
  const { state, panel, previous } = fixture()
  state.finish()
  await panel.choose()
  state.selected = image('d')
  await panel.choose()
  assert.deepEqual(state.removed,[image('c').name])
  let finish
  state.selected = new Promise(resolve => { finish = resolve })
  const picking = panel.choose()
  panel.aboutToDisappear()
  finish(image('e'))
  await picking
  assert.deepEqual(state.removed,[image('c').name,image('d').name,image('e').name])
  assert.deepEqual(readBackdrop(state.stored),previous)
})
