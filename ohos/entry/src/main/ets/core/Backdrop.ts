export interface WallAsset {
  name: string
  width: number
  height: number
}

export interface Crop {
  zoom: number
  x: number
  y: number
}

export interface WallScene {
  image?: WallAsset
  phone: Crop
  wide: Crop
  brightness: number
  blur: number
}

export interface Backdrop {
  day: WallScene
  night: WallScene
  material: number
  opacity: number
}

export interface WallFrame {
  width: number
  height: number
  x: number
  y: number
}

export function wallAssetNamed(name: string): WallAsset | undefined {
  if (typeof name !== 'string') return undefined
  const parts = /^w-[0-9a-f]{32}-([1-9]\d{0,3})x([1-9]\d{0,3})\.jpg$/.exec(name)
  if (!parts || Number(parts[1]) > 2560 || Number(parts[2]) > 2560) return undefined
  return { name, width: Number(parts[1]), height: Number(parts[2]) }
}

export function validWallAsset(asset?: WallAsset): boolean {
  if (!asset) return false
  const expected = wallAssetNamed(asset.name)
  return !!expected && expected.width === asset.width && expected.height === asset.height
}

function bounded(value: number | undefined, low: number, high: number, fallback: number): number {
  return typeof value === 'number' && Number.isFinite(value) ? Math.max(low, Math.min(value, high)) : fallback
}

export function cropOf(value?: Crop): Crop {
  return { zoom: bounded(value?.zoom, 1, 3, 1), x: bounded(value?.x, 0, 1, 0.5), y: bounded(value?.y, 0, 1, 0.5) }
}

export function sceneOf(value?: WallScene): WallScene {
  const photo = value?.image
  const image: WallAsset | undefined = photo && validWallAsset(photo) ?
    { name: photo.name, width: photo.width, height: photo.height } : undefined
  return { image, phone: cropOf(value?.phone), wide: cropOf(value?.wide),
    brightness: Math.round(bounded(value?.brightness, 30, 150, 100)),
    blur: Math.round(bounded(value?.blur, 0, 40, 0)) }
}

// Persist only app-owned basenames and normalized framing, never a picker URI.
export function backdropOf(value?: Backdrop): Backdrop {
  return { day: sceneOf(value?.day), night: sceneOf(value?.night),
    material: value?.material === 1 || value?.material === 2 ? value.material : 0,
    opacity: Math.round(bounded(value?.opacity, 55, 100, 86)) }
}

export function readBackdrop(raw: string): Backdrop {
  if (typeof raw === 'string' && raw.length > 0 && raw.length <= 4096) {
    try { return backdropOf(JSON.parse(raw) as Backdrop) } catch {}
  }
  return backdropOf()
}

// x and y describe the fraction of the overflow hidden on the leading side.
// A new aspect ratio can never expose an unpainted edge after a resize.
export function wallFrame(width: number, height: number, image: WallAsset | undefined, crop: Crop): WallFrame {
  if (!image || width <= 0 || height <= 0 || !validWallAsset(image)) return { width: 0, height: 0, x: 0, y: 0 }
  const scale = Math.max(width / image.width, height / image.height) * crop.zoom
  const w = Math.max(width, image.width * scale)
  const h = Math.max(height, image.height * scale)
  return { width: w, height: h, x: (width - w) * crop.x, y: (height - h) * crop.y }
}

export function dragCrop(base: Crop, frame: WallFrame, width: number, height: number, dx: number, dy: number): Crop {
  return cropOf({ zoom: base.zoom, x: frame.width - width > 0.5 ? base.x - dx / (frame.width - width) : base.x,
    y: frame.height - height > 0.5 ? base.y - dy / (frame.height - height) : base.y })
}

export function zoomCrop(base: Crop, frame: WallFrame, width: number, height: number, target: number): Crop {
  const zoom = bounded(target, 1, 3, base.zoom)
  const scale = zoom / base.zoom
  const w = frame.width * scale - width
  const h = frame.height * scale - height
  return cropOf({ zoom, x: w > 0.5 ? ((width / 2 - frame.x) * scale - width / 2) / w : 0.5,
    y: h > 0.5 ? ((height / 2 - frame.y) * scale - height / 2) / h : 0.5 })
}

export function wallAssets(value: Backdrop): WallAsset[] {
  const assets: WallAsset[] = []
  if (value.day.image) assets.push(value.day.image)
  if (value.night.image && value.night.image.name !== value.day.image?.name) assets.push(value.night.image)
  return assets
}

export interface CardSurface {
  tint: string
  frosted: boolean
  light: boolean
  adjustable: boolean
}

// An empty tint selects the live theme resource. The editor can preview the
// opposite mode, so it always resolves its own draft palette.
export function cardSurface(value: Backdrop, dark: boolean, wallpaper: boolean, preview: boolean = false): CardSurface {
  const adjustable = value.material === 1 || (value.material === 0 && wallpaper)
  const opacity = adjustable ? value.opacity : 100
  return {
    tint: preview || opacity < 100 ? cardTint(dark, opacity) : '',
    frosted: value.material === 1 && opacity < 100,
    light: value.material === 0,
    adjustable
  }
}

function cardTint(dark: boolean, opacity: number): string {
  const alpha = Math.round(bounded(opacity, 55, 100, 100) * 2.55).toString(16).padStart(2, '0')
  return '#' + alpha + (dark ? '1C1C1E' : 'FFFFFF')
}
