// A queued copy owns no persistent path or share URL. The consumer closes
// the verified read handle before disposing the temporary bytes on every try.
import { fileIo as fs } from '@kit.CoreFileKit'

export interface CopySource {
  readonly name: string
  readonly bytes: number
  valid(): boolean
  checkNetwork?(): void
  prepare(check: () => void, progress: (done: number) => void): Promise<fs.File>
  cancel(): void
  dispose(): Promise<void>
}
