import { common } from '@kit.AbilityKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { image } from '@kit.ImageKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { util } from '@kit.ArkTS'
import { Backdrop, readBackdrop, validWallAsset, WallAsset, wallAssetNamed, wallAssets } from './Backdrop'

const LONG_EDGE = 2560
const INPUT_LIMIT = 32 * 1024 * 1024
const OUTPUT_LIMIT = 12 * 1024 * 1024
const LOCAL = '请选择已保存在本机的图片'
const LARGE = '图片过大，请缩小后再选择'
const CROP = '图片过长，请先裁剪至 12∶1 以内'
const INVALID = '无法读取这张图片，请换一张'
const SAVE = '无法保存背景图片，请检查可用空间'

function tooLong(width: number, height: number): boolean {
  return Math.max(width, height) > Math.min(width, height) * 12
}

function checkFile(stat: fs.Stat): void {
  // FileIO Stat.location is a bit mask. A local copy may also be synced.
  const location = Number(stat.location)
  if (!stat.isFile() || (location !== 1 && location !== 3)) throw new Error(LOCAL)
  if (!Number.isSafeInteger(stat.size) || stat.size < 1) throw new Error(INVALID)
  if (stat.size > INPUT_LIMIT) throw new Error(LARGE)
}

function checkUri(uri: string): void {
  if (!/^file:\/\/media\/Photo\/[1-9]\d*(?:\/[^/?#\\]+){0,2}$/.test(uri) ||
    uri.length > 4096 || /%2f|%5c/i.test(uri) || new fileUri.FileUri(uri).isRemoteUri()) throw new Error(LOCAL)
  const decoded = decodeURIComponent(uri)
  if (/[\x00-\x1f\x7f\\]/.test(decoded) || /\/\.{1,2}(\/|$)/.test(decoded)) throw new Error(LOCAL)
}

function desiredSize(info: image.ImageInfo): image.Size {
  const type = info.mimeType.toLowerCase()
  if (!['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif', 'image/bmp'].includes(type)) {
    throw new Error(INVALID)
  }
  const width = info.size.width
  const height = info.size.height
  if (!Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width < 1 || height < 1) throw new Error(INVALID)
  if (tooLong(width, height)) throw new Error(CROP)
  const edge = Math.max(width, height)
  if (edge > 12288 || width * height > (type === 'image/jpeg' ? 8192 * 6144 : 24000000)) throw new Error(LARGE)
  const ratio = Math.min(1, LONG_EDGE / edge)
  return { width: Math.min(LONG_EDGE, Math.ceil(width * ratio)), height: Math.min(LONG_EDGE, Math.ceil(height * ratio)) }
}

async function orientation(source: image.ImageSource): Promise<number> {
  let raw = ''
  try {
    raw = await source.getImageProperty(image.PropertyKey.ORIENTATION, { index: 0, defaultValue: 'Top-left' })
  } catch {
    // Images without EXIF are already in their display orientation.
    return 1
  }
  if (/^[1-8]$/.test(raw)) return Number(raw)
  const names = ['top-left', 'top-right', 'bottom-right', 'bottom-left',
    'left-top', 'right-top', 'right-bottom', 'left-bottom']
  return Math.max(1, names.indexOf(raw.trim().toLowerCase()) + 1)
}

async function orient(pixels: image.PixelMap, value: number): Promise<void> {
  if ([2, 5, 7].includes(value)) await pixels.flip(true, false)
  if (value === 4) await pixels.flip(false, true)
  if (value === 3) await pixels.rotate(180)
  else if (value === 5 || value === 8) await pixels.rotate(270)
  else if (value === 6 || value === 7) await pixels.rotate(90)
}

function directory(context: common.UIAbilityContext, create: boolean): string {
  const dir = context.filesDir + '/wallpapers'
  if (create && !fs.accessSync(dir)) fs.mkdirSync(dir)
  const stat = fs.lstatSync(dir)
  if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error(SAVE)
  return dir
}

function assetPath(context: common.UIAbilityContext, asset: WallAsset): string {
  if (!validWallAsset(asset)) return ''
  const path = directory(context, false) + '/' + asset.name
  const stat = fs.lstatSync(path)
  return stat.isFile() && !stat.isSymbolicLink() ? path : ''
}

// These checks are deliberately bounded: resolving an ArkUI Image URI must
// not synchronously decode a large photo or follow a link outside the folder.
function jpeg(path: string): boolean {
  const file = fs.openSync(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW)
  try {
    const size = fs.statSync(file.fd).size
    if (!Number.isSafeInteger(size) || size < 16 || size > OUTPUT_LIMIT) return false
    const head = new Uint8Array(2)
    const tail = new Uint8Array(2)
    return fs.readSync(file.fd, head.buffer, { offset: 0, length: 2 }) === 2 && head[0] === 255 && head[1] === 216 &&
      fs.readSync(file.fd, tail.buffer, { offset: size - 2, length: 2 }) === 2 && tail[0] === 255 && tail[1] === 217
  } finally {
    fs.closeSync(file)
  }
}

async function store(context: common.UIAbilityContext, pixels: image.PixelMap): Promise<WallAsset> {
  const size = (await pixels.getImageInfo()).size
  const id = util.generateRandomUUID(true).replace(/-/g, '').toLowerCase()
  const asset: WallAsset = { name: 'w-' + id + '-' + size.width + 'x' + size.height + '.jpg',
    width: size.width, height: size.height }
  if (!validWallAsset(asset)) throw new Error(INVALID)
  if (tooLong(asset.width, asset.height)) throw new Error(CROP)
  const path = directory(context, true) + '/' + asset.name
  if (fs.accessSync(path)) throw new Error(SAVE)
  const output = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW)
  try {
    try {
      const packer = image.createImagePacker()
      try {
        await packer.packToFile(pixels, output.fd, { format: 'image/jpeg', quality: 90, needsPackProperties: false,
          desiredDynamicRange: image.PackingDynamicRange.SDR })
      } finally {
        await packer.release()
      }
      await fs.fsync(output.fd)
    } finally {
      await fs.close(output)
    }
    if (!jpeg(path)) throw new Error(SAVE)
    return asset
  } catch {
    WallpaperFile.remove(context, asset)
    throw new Error(SAVE)
  }
}

export class WallpaperFile {
  private static busy: boolean = false
  private static started: boolean = false

  static restore(context: common.UIAbilityContext, raw: string): Backdrop {
    const value = readBackdrop(raw)
    // Only the first synchronous restore precedes all editors. A terminated
    // process can leave an uncommitted image in this private directory.
    if (WallpaperFile.started || WallpaperFile.busy) return value
    WallpaperFile.started = true
    if (raw !== '' && JSON.stringify(value) !== raw) return value
    try {
      const keep = wallAssets(value)
      const dir = directory(context, false)
      for (const name of fs.listFileSync(dir, { listNum: 12, recursion: false })) {
        if (keep.some((file: WallAsset) => file.name === name)) continue
        const asset = wallAssetNamed(name)
        if (asset) WallpaperFile.remove(context, asset)
      }
    } catch {}
    return value
  }

  static async choose(context: common.UIAbilityContext): Promise<WallAsset | undefined> {
    if (WallpaperFile.busy) throw new Error('正在选择背景图片')
    WallpaperFile.busy = true
    let input: fs.File | undefined
    let source: image.ImageSource | undefined
    let pixels: image.PixelMap | undefined
    let failure = '无法打开系统图库，请稍后重试'
    try {
      const options = new photoAccessHelper.PhotoSelectOptions()
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE
      options.maxSelectNumber = 1
      options.isPhotoTakingSupported = false
      if (deviceInfo.sdkApiVersion >= 22) {
        // assetFilter replaces MIMEType. Keep both conditions in one group.
        options.assetFilter = [
          { operationType: photoAccessHelper.OperationType.BEGIN_WRAP },
          { operationType: photoAccessHelper.OperationType.EQUAL_TO, field: photoAccessHelper.PhotoKeys.PHOTO_TYPE,
            value: [photoAccessHelper.PhotoType.IMAGE] },
          { operationType: photoAccessHelper.OperationType.AND },
          { operationType: photoAccessHelper.OperationType.IN, field: photoAccessHelper.PhotoKeys.POSITION,
            value: [photoAccessHelper.PositionType.LOCAL, photoAccessHelper.PositionType.LOCAL_AND_CLOUD] },
          { operationType: photoAccessHelper.OperationType.END_WRAP }
        ]
      }
      const selection = await new photoAccessHelper.PhotoViewPicker().select(options)
      if (!selection.photoUris.length) return undefined
      if (selection.photoUris.length !== 1) throw new Error('请只选择一张图片')
      const uri = selection.photoUris[0]
      failure = LOCAL
      checkUri(uri)
      // Leave the picker callback before using the selected read-only grant.
      await new Promise<void>((resolve) => setTimeout(resolve, 0))
      if (deviceInfo.sdkApiVersion >= 22) checkFile(await fs.stat(uri))
      input = await fs.open(uri, fs.OpenMode.READ_ONLY)
      checkFile(await fs.stat(input.fd))
      failure = INVALID
      source = image.createImageSource(input.fd)
      const size = desiredSize(await source.getImageInfo(0))
      const direction = await orientation(source)
      pixels = await source.createPixelMap({ index: 0, desiredSize: size, editable: true,
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888, desiredDynamicRange: image.DecodingDynamicRange.SDR })
      const decoded = (await pixels.getImageInfo()).size
      if (decoded.width !== size.width || decoded.height !== size.height) throw new Error(INVALID)
      await orient(pixels, direction)
      failure = SAVE
      return await store(context, pixels)
    } catch (error) {
      const reason = (error as Error).message
      if ([LOCAL, LARGE, CROP, INVALID, '请只选择一张图片'].includes(reason)) throw new Error(reason)
      throw new Error(failure)
    } finally {
      try { await pixels?.release() } catch {}
      try { await source?.release() } catch {}
      try { if (input) await fs.close(input) } catch {}
      WallpaperFile.busy = false
    }
  }

  static uri(context: common.UIAbilityContext, asset: WallAsset): string {
    try {
      const path = assetPath(context, asset)
      if (path && !tooLong(asset.width, asset.height) && jpeg(path)) return fileUri.getUriFromPath(path)
    } catch {}
    return ''
  }

  static remove(context: common.UIAbilityContext, asset: WallAsset): void {
    try {
      const path = assetPath(context, asset)
      if (path) fs.unlinkSync(path)
    } catch {}
  }
}
