import { media } from '@kit.MediaKit'
import { image } from '@kit.ImageKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'

export async function saveFrame(ctx: common.UIAbilityContext, path: string, ms: number): Promise<boolean> {
  const input = await fs.open(path, fs.OpenMode.READ_ONLY)
  let reader: media.AVImageGenerator | undefined
  let frame: image.PixelMap | undefined
  let packer: image.ImagePacker | undefined
  let output: fs.File | undefined
  try {
    reader = await media.createAVImageGenerator()
    reader.fdSrc = { fd: input.fd }
    frame = await reader.fetchFrameByTime(Math.floor(ms * 1000), media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, {})
    const options = new picker.DocumentSaveOptions()
    options.newFileNames = ['wenxi-' + Date.now().toString() + '.jpg']
    const paths = await new picker.DocumentViewPicker(ctx).save(options)
    if (paths.length === 0) {
      return false
    }
    output = await fs.open(paths[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
    packer = image.createImagePacker()
    await packer.packToFile(frame, output.fd, { format: 'image/jpeg', quality: 92 })
    return true
  } finally {
    await packer?.release().catch(() => {})
    await frame?.release().catch(() => {})
    await reader?.release().catch(() => {})
    await fs.close(input).catch(() => {})
    if (output !== undefined) {
      await fs.close(output).catch(() => {})
    }
  }
}
