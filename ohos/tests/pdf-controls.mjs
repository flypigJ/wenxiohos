import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import test from 'node:test'

const source = readFileSync(new URL('../entry/src/main/ets/media/PdfControls.ets', import.meta.url), 'utf8')
const logic = source.slice(source.indexOf('class PdfEvents'), source.indexOf('  build()'))
  .replace(/@Component\s+export struct /, 'class ').replaceAll('@State ', '') + '}'
const PageFit = { FIT_NONE: 0, FIT_WIDTH: 2 }
const PdfControls = new Function('pdfService',
  stripTypeScriptTypes(logic, { mode: 'transform' }) + '\nreturn PdfControls')({ PageFit })

function controls(fitted = 0.8) {
  const view = new PdfControls()
  const actions = []
  let fit = PageFit.FIT_WIDTH, zoom = fitted, valid = true
  const controller = {
    getPageCount: () => 12, getPageIndex: () => 2,
    getPageFit: () => fit, getPageZoom: () => zoom,
    registerPageChangedListener(fn) { this.page = fn },
    registerScaleChangedListener(fn) { this.scale = fn },
    goToPage(index) { actions.push(['page', index]); this.page(index) },
    setPageZoom(value) { actions.push(['zoom', value]); this.pinch(value) },
    pinch(value) { fit = PageFit.FIT_NONE; zoom = value; this.scale(zoom) },
    setPageFit(mode) { actions.push(['fit', mode]); fit = mode; zoom = fitted; this.scale(zoom) }
  }
  view.controller = controller
  view.valid = () => valid
  view.aboutToAppear()
  return { view, actions, controller, invalidate() { valid = false } }
}

test('PDF page numbers track scrolling, preserve input, and submit one bounded zero-based jump', () => {
  const { view, actions, controller } = controls()
  assert.equal(view.draft, '3')
  view.editing = true
  view.edit('99')
  controller.page(5)
  assert.equal(view.draft, '99')
  assert.equal(view.page, 6)
  view.submit()
  view.editing = false
  view.submit()
  assert.equal(view.draft, '12')
  view.go(view.page + 1)
  view.go(view.page - 1)
  view.edit('0')
  view.submit()
  controller.page(12)
  controller.page(-1)
  assert.equal(view.draft, '1')
  controller.page(3)
  view.edit('')
  view.submit()
  assert.equal(view.draft, '4')
  assert.deepEqual(actions, [['page', 11], ['page', 10], ['page', 0]])
})

test('PDF zoom uses the fitted width, follows pinches and respects both button and native limits', () => {
  const { view, actions, controller } = controls()
  view.resize(1)
  assert.equal(view.zoom, 1)
  controller.pinch(3.9)
  view.resize(1)
  view.resize(1)
  controller.pinch(0.5)
  view.resize(-1)
  view.resize(-1)
  view.resize(0)
  assert.equal(view.zoom, 0.8)
  assert.deepEqual(actions, [['zoom', 1], ['zoom', 4], ['zoom', 0.4], ['fit', PageFit.FIT_WIDTH]])
  const large = controls(3)
  large.controller.pinch(9.9)
  large.view.resize(1)
  assert.equal(large.view.zoom, 10)
  const small = controls(0.12)
  small.view.resize(-1)
  assert.equal(small.view.zoom, 0.1)
})

test('PDF callbacks cannot change a reopened view and invalid ownership blocks further actions', () => {
  const { view, actions, controller, invalidate } = controls()
  const oldPage = controller.page, oldScale = controller.scale
  const getFit = controller.getPageFit
  controller.getPageFit = () => { throw new Error('released') }
  oldScale(2)
  assert.equal(view.zoom, 0.8)
  controller.getPageFit = getFit
  view.aboutToDisappear()
  view.aboutToAppear()
  oldPage(6)
  oldScale(2)
  assert.equal(view.page, 3)
  assert.equal(view.zoom, 0.8)
  controller.page(4)
  invalidate()
  controller.page(9)
  controller.pinch(3)
  view.go(1)
  view.resize(1)
  view.resize(0)
  assert.equal(view.page, 5)
  assert.equal(view.zoom, 0.8)
  assert.deepEqual(actions, [])
})
