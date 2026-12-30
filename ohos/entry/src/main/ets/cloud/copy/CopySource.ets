// A queued copy owns no persistent path or share URL. The consumer closes
// the verified read handle before disposal or a bounded foreground retry.
import { fileIo as fs } from '@kit.CoreFileKit'
import { CopyBinding } from '../AccountStore'
import { DriveFile } from '../Files'

// Ephemeral input to the recovery fingerprint. Never serialize this object.
export interface CopyOrigin {
  platform: string
  ownerId: string
  parent: string
  wifi: boolean
  item: DriveFile
}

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
  directory?: DriveFile
  source?: CopySource
  verify: (check: () => void) => Promise<void>
}

export interface CopyPlan {
  directories: CopyNode[]
  files: CopyNode[]
  total: number
}

export interface CopyJournal {
  readonly completed: number
  readonly done: number
  apply(plan: CopyPlan): void
  submitting(node: CopyNode | undefined, target: string, digest?: string): void
  confirmed(node: CopyNode | undefined, target: string, identity: string, bytes: number): void
  declined(node: CopyNode | undefined, target: string): void
}

export interface CopySource {
  readonly name: string
  readonly folder?: boolean
  readonly manualResume?: boolean
  readonly verifiedDigest?: string
  origin?(): CopyOrigin | undefined
  scan?(check: () => void): Promise<CopyPlan>
  readonly bytes: number
  readonly pendingLength?: boolean
  readonly cached?: boolean
  matchesCache?(stat: fs.Stat): boolean
  valid(): boolean
  checkNetwork?(): void
  prepare(check: () => void, progress: (done: number) => void, reuse?: ReuseFile,
    acceptLength?: (bytes: number) => void, retry?: CopyBinding): Promise<fs.File | undefined>
  cancel(): void
  dispose(retry?: CopyBinding): Promise<void>
}
