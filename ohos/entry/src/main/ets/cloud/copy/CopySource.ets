// A queued copy owns no persistent path or share URL. The consumer closes
// the verified read handle before disposing the temporary bytes on every try.
import { fileIo as fs } from '@kit.CoreFileKit'

// True means the destination has already confirmed this exact original.
// A declined probe returns false. A failed or ambiguous write must throw.
export type ReuseFile = (md5: string) => Promise<boolean>

// A folder scan is read-only and completes before any destination change.
// identity and remote always refer to a verified destination, never a source.
export interface CopyNode {
  name: string
  parent?: CopyNode
  identity: string
  remote: string
  skipped?: boolean
  source?: CopySource
  verify: (check: () => void) => Promise<void>
}

export interface CopyPlan {
  directories: CopyNode[]
  files: CopyNode[]
  total: number
}

export interface CopySource {
  readonly name: string
  readonly folder?: boolean
  scan?(check: () => void): Promise<CopyPlan>
  readonly bytes: number
  readonly pendingLength?: boolean
  valid(): boolean
  checkNetwork?(): void
  prepare(check: () => void, progress: (done: number) => void, reuse?: ReuseFile,
    acceptLength?: (bytes: number) => void): Promise<fs.File | undefined>
  cancel(): void
  dispose(): Promise<void>
}
