import { asset } from '@kit.AssetStoreKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'

// Keep credentials on the unlocked device only. The key is an opaque local ID.
function key(alias: string): asset.AssetMap {
  const query: asset.AssetMap = new Map()
  query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto('wenxi.' + alias))
  return query
}

export class Secrets {
  static async put(alias: string, value: string): Promise<void> {
    const data = key(alias)
    data.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(value))
    data.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
    data.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER)
    data.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE)
    await asset.add(data)
  }

  static async read(alias: string): Promise<string> {
    const query = key(alias)
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL)
    try {
      const result = await asset.query(query)
      const bytes = result[0]?.get(asset.Tag.SECRET) as Uint8Array
      return bytes ? util.TextDecoder.create('utf-8').decodeToString(bytes) : ''
    } catch (error) {
      if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) return ''
      throw new Error('请解锁设备后重试')
    }
  }

  static async remove(alias: string): Promise<void> {
    try { await asset.remove(key(alias)) } catch (error) {
      if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) throw new Error('未能清除本机授权')
    }
  }
}
