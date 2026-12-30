import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

function lights(version, supported, distribution = version < 20 ? 50100 : version < 26 ? 60000 : 260000) {
  const src = readFileSync(new URL('../entry/src/main/ets/core/TouchLight.ets', import.meta.url), 'utf8')
    .replace(/^import .*$/gm, '').replace(/^export /gm, '')
  const hds = {
    PressShadowType: { BLEND_GRADIENT: 1, BLEND_WHITE: 2, NONE: 0 },
    PointLightSourceType: { BRIGHT: 2, SOFT: 1, NONE: 0 },
    PointLightIlluminatedType: { DEFAULT_FEATHERING_BORDER: 20, NONE: 0 },
    HdsEffectBuilder: class {
      pointLight(options) { this.light = options; return this }
      pressShadow(value) { this.shadow = value; return this }
      buildEffect() { return { light: this.light, shadow: this.shadow } }
    }
  }
  return new Function('deviceInfo', 'canIUse', 'hdsEffect', 'Color', '$r',
    stripTypeScriptTypes(src, { mode: 'transform' }) +
      '\nreturn { fixedLight, receiveLight, pressLight, rowPress, supportsPressLight }')(
      { sdkApiVersion: version, distributionOSApiVersion: distribution }, () => supported,
      supported && version >= 20 && distribution >= 60000 ? hds : undefined, { Transparent: 0 }, key => key)
}

test('fixed button lights nearby controls only while pressed and releases the source on cancellation', () => {
  const ui = lights(26, true)
  const effects = []
  const target = { visualEffect: e => effects.push(e) }
  ui.receiveLight.applyNormalAttribute(target)
  ui.fixedLight.applyNormalAttribute(target)
  ui.fixedLight.applyPressedAttribute(target)
  ui.fixedLight.applyNormalAttribute(target)
  assert.deepEqual(effects.map(e => e.light.illuminatedType), [20, 20, 20, 20])
  assert.deepEqual(effects.map(e => e.light.sourceType), [undefined, 0, 2, 0])
  assert.deepEqual(effects.map(e => e.shadow), [undefined, 0, 1, 0])
})

test('ordinary buttons and moving rows always show local feedback, even without a light receiver', () => {
  for (const [version, supported] of [[18, false], [20, true], [26, false], [26, true]]) {
    const ui = lights(version, supported)
    for (const modifier of [ui.pressLight, ui.rowPress]) {
      const colors = []
      const target = { colorBlend: color => colors.push(color) }
      modifier.applyPressedAttribute(target)
      modifier.applyNormalAttribute(target)
      assert.deepEqual(colors, ['app.color.touch_tint', 0])
    }
    assert.equal(ui.supportsPressLight(), supported)
    if (!supported) {
      ui.fixedLight.applyPressedAttribute({})
      ui.receiveLight.applyNormalAttribute({})
    }
  }
})

test('fixed controls retain native fallback without both the HDS release and ArkUI modifier support', () => {
  for (const ui of [lights(18, true), lights(18, true, 60000), lights(20, true, 50100)]) {
    assert.equal(ui.supportsPressLight(), false)
    ui.fixedLight.applyPressedAttribute({})
    ui.receiveLight.applyNormalAttribute({})
  }
  const early = lights(20, true)
  let shadow
  early.fixedLight.applyPressedAttribute({ visualEffect:e=>{ shadow=e.shadow } })
  assert.equal(shadow, 1)
})
