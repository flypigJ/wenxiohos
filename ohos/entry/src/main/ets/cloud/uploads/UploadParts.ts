// AGPL-3.0-only. One connection pool shared by local files and relays.
// A lease covers the part buffer, its grant/signature, and the payload.
export interface PartOwner {
  submitted: boolean
  check(): void
  abortParts?(): void
}

export interface PartSource {
  readonly size: number
  readPart(offset: number, length: number): Promise<ArrayBuffer>
  unchanged(): Promise<void>
  uploading(bytes: number): void
}

export interface PartPlan {
  indexes?: number[]
  inspect?: (index: number, data: ArrayBuffer) => void
  sequential?: boolean
  once?: boolean
}

type PartSend = (index: number, data: ArrayBuffer, progress: (ratio: number) => void) => Promise<void>

interface PartWait {
  owner: PartOwner
  wake: (granted: boolean) => void
}

interface PartLimit {
  blocked: boolean
  waiting?: Promise<void>
}

class TemporaryPartFailure extends Error {
  readonly delay: number
  cooldown?: Promise<void>

  constructor(reason: string, delay: number) {
    super(reason)
    this.delay = delay
  }
}

// Called only for payload requests. Do not keep a URL, a raw response or
// any headers on an error. Only definite connection/gateway failures qualify.
export function partFailure(status: number, body: string, retryAfter: string): Error {
  const reason = status === 429 ? 'rate-limit' : 'network'
  if (![0, 408, 429, 500, 502, 503, 504].includes(status)) return new Error('refused')
  const text = body.trim()
  const prefix = /^(\d{3})\s+/.exec(text)
  if (text.length > 128 || (prefix && Number(prefix[1]) !== status) ||
    (text && !/^(?:\d{3}\s+)?(?:Request Timeout|Too Many Requests|Internal Server Error|Bad Gateway|Service (?:Temporarily )?Unavailable|Gateway Time-?out)$/i.test(text))) {
    return new Error(reason)
  }
  let delay = 0
  if (/^\d+$/.test(retryAfter)) delay = Number(retryAfter) * 1000
  else if (retryAfter) {
    const date = Date.parse(retryAfter)
    if (!Number.isFinite(date) || new Date(date).toUTCString() !== retryAfter) return new Error(reason)
    delay = Math.max(0, date - Date.now())
  }
  // Never shorten a server delay. Defer a long or ambiguous limit to the user.
  if (delay > 30000 || (status === 429 && delay <= 0)) return new Error(reason)
  return new TemporaryPartFailure(reason, delay)
}

export class UploadParts {
  private static active: number = 0
  private static waiting: PartWait[] = []
  private static timers: Set<PartWait> = new Set<PartWait>()
  private static limits: Map<PartOwner, PartLimit> = new Map<PartOwner, PartLimit>()

  // Install the limit as soon as a payload is rejected. A sibling may
  // already be inside an asynchronous grant or signature operation.
  static noteLimit(owner: PartOwner, error: Error): Error {
    const limit = UploadParts.limits.get(owner)
    if (!limit || error.message !== 'rate-limit') return error
    if (!(error instanceof TemporaryPartFailure)) {
      limit.blocked = true
      return error
    }
    if (!error.cooldown) {
      const wait = UploadParts.pause(owner, error.delay)
      const barrier = limit.waiting ? Promise.all([limit.waiting, wait]).then(() => {}) : wait
      limit.waiting = barrier
      error.cooldown = barrier
      barrier.then(() => {
        if (limit.waiting === barrier) limit.waiting = undefined
      })
    }
    return error
  }

  static cooldown(owner: PartOwner): Promise<void> | undefined {
    const limit = UploadParts.limits.get(owner)
    if (!limit) return undefined
    owner.check()
    if (limit.blocked) throw new Error('rate-limit')
    return limit.waiting
  }

  static cancel(owner: PartOwner): void {
    UploadParts.waiting = UploadParts.waiting.filter((slot: PartWait) => {
      if (slot.owner !== owner) return true
      slot.wake(false)
      return false
    })
    UploadParts.timers.forEach((slot: PartWait) => {
      if (slot.owner === owner) slot.wake(false)
    })
  }

  static async once<T>(owner: PartOwner, work: () => Promise<T>): Promise<T> {
    owner.check()
    if (UploadParts.active < 6) UploadParts.active++
    else {
      const granted = await new Promise<boolean>((resolve) => {
        UploadParts.waiting.push({ owner, wake: resolve })
      })
      if (!granted) throw new Error('cancel')
    }
    try {
      owner.check()
      return await work()
    } finally {
      const next = UploadParts.waiting.shift()
      if (next) next.wake(true)
      else UploadParts.active--
    }
  }

  static pause(owner: PartOwner, ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      let timer = -1
      const wait: PartWait = { owner, wake: (_granted: boolean): void => {
        UploadParts.timers.delete(wait)
        if (timer >= 0) clearTimeout(timer)
        resolve()
      } }
      UploadParts.timers.add(wait)
      timer = setTimeout(() => wait.wake(true), ms)
    })
  }

  // Callers opt in only for numbered, uncommitted storage parts. In particular,
  // neither a grant API failure nor a missing final receipt is retryable.
  static async send(owner: PartOwner, file: PartSource, size: number, send: PartSend,
    plan: PartPlan = {}): Promise<void> {
    const count = plan.indexes?.length ?? Math.ceil(file.size / size)
    if (!Number.isSafeInteger(count) || count < 0 || count > 10000) throw new Error('range')
    let done = 0
    if (plan.indexes) {
      done = file.size
      for (const i of plan.indexes) done -= Math.min(size, file.size - i * size)
    }
    file.uploading(done)
    let next = 0
    let failed: Error | undefined
    let reading = Promise.resolve()
    const check = (): void => {
      if (failed) throw failed
      owner.check()
    }
    const run = async (i: number): Promise<void> => {
      check()
      const offset = i * size
      const length = Math.min(size, file.size - offset)
      // One ordered pass per file descriptor. A retry reuses these very bytes
      // without appending twice to an ordered full-file checksum.
      const ready = reading.then(async (): Promise<ArrayBuffer> => {
        check()
        const bytes = await file.readPart(offset, length)
        check()
        if (bytes.byteLength !== length) throw new Error('changed')
        plan.inspect?.(i, bytes)
        return bytes
      })
      reading = ready.then(() => {}, () => {})
      const bytes = await ready
      let credited = 0
      const report = (value: number): void => {
        if (!failed && value > credited) {
          done += value - credited
          credited = value
          file.uploading(done)
        }
      }
      const progress = (ratio: number): void => report(Math.floor((length - 1) * Math.min(1, ratio)))
      for (let attempt = 0; ; attempt++) {
        let held = UploadParts.cooldown(owner)
        while (held && !failed) {
          await held
          held = UploadParts.cooldown(owner)
        }
        check()
        if (attempt) await file.unchanged()
        check()
        if (owner.submitted && !plan.once) throw new Error('pending')
        try {
          await send(i, bytes, progress)
          check()
          report(length)
          return
        } catch (error) {
          check()
          if (!(error instanceof TemporaryPartFailure) || plan.once || owner.submitted || attempt >= 2) throw error as Error
          UploadParts.noteLimit(owner, error)
          const minimum = (attempt + 1) * 1000
          if (error.cooldown && error.delay >= minimum) await error.cooldown
          else await UploadParts.pause(owner, Math.max(minimum, error.delay))
        }
      }
    }
    const worker = async (): Promise<void> => {
      try {
        while (!failed && next < count) {
          const index = next++
          const i = plan.indexes ? plan.indexes[index] : index
          await UploadParts.once(owner, () => run(i))
        }
      } catch (error) {
        if (!failed) {
          failed = error as Error
          UploadParts.cancel(owner)
          owner.abortParts?.()
        }
      }
    }
    const workers: Promise<void>[] = []
    const limit = plan.sequential || plan.once ? 1 : 3
    if (UploadParts.limits.has(owner)) throw new Error('pending')
    UploadParts.limits.set(owner, { blocked: false })
    try {
      for (let i = 0; i < Math.min(count, limit); i++) workers.push(worker())
      await Promise.all(workers)
    } finally {
      UploadParts.limits.delete(owner)
    }
    if (failed) throw failed
    owner.check()
  }
}
