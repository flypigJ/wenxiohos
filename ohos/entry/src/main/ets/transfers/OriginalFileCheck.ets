// One foreground pass over the sandbox original. No read buffer or hash
// state survives a process restart. A replacement must never reuse a pass.
import { batteryInfo } from '@kit.BasicServicesKit'
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { Download } from './TransferModel'

const READ_BYTES = 256 * 1024

export class OriginalFileCheck {
  private stream?: hash.HashStream
  private offset: number = 0
  private static nextPowerCheck: number = 0
  private static lowPower: boolean = false

  static identity(item: Download, stat: fs.Stat): string {
    if (!stat.isFile() || !item.owner || !item.expectedSize || stat.size !== item.expectedSize ||
      !stat.ino || stat.mtimeNs === undefined || stat.ctimeNs === undefined) throw new Error('changed')
    const key = hash.createHash('sha256')
    const fields = [item.platform, item.owner, item.tid, item.file, String(stat.size), String(stat.ino),
      String(stat.mtimeNs), String(stat.ctimeNs)]
    key.update(new util.TextEncoder().encodeInto(JSON.stringify(fields)).buffer as ArrayBuffer)
    return key.digest().toLowerCase()
  }

  static same(item: Download, path: string, identity: string): boolean {
    try { return OriginalFileCheck.identity(item, fs.statSync(path)) === identity }
    catch { return false }
  }

  private static savingPower(): boolean {
    if (Date.now() >= OriginalFileCheck.nextPowerCheck) {
      OriginalFileCheck.nextPowerCheck = Date.now() + 30000
      try {
        const charge = batteryInfo.batterySOC
        OriginalFileCheck.lowPower = charge >= 0 && charge <= 20
      } catch { OriginalFileCheck.lowPower = false }
    }
    return OriginalFileCheck.lowPower
  }

  async read(item: Download, path: string, identity: string, active: () => boolean): Promise<string> {
    if (!active()) return ''
    if (!OriginalFileCheck.same(item, path, identity)) throw new Error('changed')
    const file = await fs.open(path, fs.OpenMode.READ_ONLY)
    try {
      if (!active()) return ''
      if (OriginalFileCheck.identity(item, await fs.stat(file.fd)) !== identity) throw new Error('changed')
      if (!this.stream) this.stream = hash.createHash('md5')
      const stream = this.stream
      const buffer = new ArrayBuffer(Math.min(item.expectedSize, READ_BYTES))
      let powerBytes = 0
      while (this.offset < item.expectedSize) {
        if (!active()) return ''
        const length = Math.min(buffer.byteLength, item.expectedSize - this.offset)
        const count = await fs.read(file.fd, buffer, { offset: this.offset, length })
        if (!active()) return ''
        if (!Number.isInteger(count) || count <= 0 || count > length) throw new Error('read')
        stream.update(count === buffer.byteLength ? buffer : buffer.slice(0, count))
        this.offset += count
        powerBytes += count
        if (powerBytes >= 1024 * 1024) {
          powerBytes = 0
          if (OriginalFileCheck.savingPower()) await new Promise<void>((resolve) => setTimeout(resolve, 12))
        }
      }
      if (!active()) return ''
      if (OriginalFileCheck.identity(item, await fs.stat(file.fd)) !== identity) throw new Error('changed')
      if (!active()) return ''
      return stream.digest().toLowerCase()
    } finally { await fs.close(file.fd) }
  }
}
