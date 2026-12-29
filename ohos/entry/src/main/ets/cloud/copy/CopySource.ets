// A queued copy owns no persistent path or share URL. The consumer closes
// the verified read handle before disposing the temporary bytes on every try.
import { fileIo as fs } from '@kit.CoreFileKit'

// True means the destination has already confirmed this exact original.
// A declined probe returns false. A failed or ambiguous write must throw.
export type ReuseFile = (md5: string) => Promise<boolean>

export interface CopySource {
  readonly name: string
  readonly bytes: number
  valid(): boolean
  checkNetwork?(): void
  prepare(check: () => void, progress: (done: number) => void, reuse?: ReuseFile): Promise<fs.File | undefined>
  cancel(): void
  dispose(): Promise<void>
}
