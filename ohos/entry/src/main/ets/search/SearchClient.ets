import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { SearchJob, SearchRow } from './SearchFlow'
import { Probe, probeFor, probeResult, SEARCH_BATCH, SearchHealth } from './SearchProbe'
import { hits, Query, queryFor, SearchHit, Source } from './Lookup'

const RULE_GROUP = 'https://raw.githubusercontent.com/gudianxingkongmeng/wenxi-OH/main/rules/search-rules.json'

interface ProbeJob {
  row: SearchRow
  probe: Probe
}

export class SearchClient {
  private sessions: Set<rcp.Session> = new Set<rcp.Session>()
  private stopped: boolean = false
  private blocked: Set<string> = new Set<string>()
  private remaining: number = SEARCH_BATCH
  private until: number = 0

  cancel(): void {
    this.stopped = true
    this.sessions.forEach((s: rcp.Session) => {
      try {
        s.cancel()
      } catch (_) {
        // The request may already have finished.
      }
    })
  }

  private async fetch(q: Query, limit: number, headers?: Record<string, string>): Promise<string> {
    if (this.stopped) throw new Error('已停止')
    const session = rcp.createSession()
    this.sessions.add(session)
    try {
      const req = new rcp.Request(q.url)
      req.configuration = {
        transfer: { autoRedirect: false, timeout: { connectMs: Math.min(6000, q.timeout), transferMs: q.timeout } }
      }
      req.headers = headers ?? { 'Accept': 'application/json, text/html, text/plain', 'User-Agent': 'wenxiohos' }
      if (q.post) {
        req.method = 'POST'
        req.headers = { 'Content-Type': 'application/json', 'User-Agent': 'wenxiohos' }
        req.content = q.data
      }
      let size = 0
      const bytes = new Uint8Array(limit)
      req.destination = (data: ArrayBuffer): void => {
        if (size + data.byteLength > limit) {
          size = limit + 1
          session.cancel()
          return
        }
        bytes.set(new Uint8Array(data), size)
        size += data.byteLength
      }
      const res = await session.fetch(req)
      if (res.statusCode === 429) throw new Error('limited')
      if (res.statusCode !== 200 || size > limit || this.stopped) throw new Error('来源不可用')
      return util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(0, size))
    } finally {
      this.sessions.delete(session)
      session.close()
    }
  }

  group(): Promise<string> {
    const req: Query = { url: RULE_GROUP, timeout: 12000, post: false, data: '' }
    return this.fetch(req, 512 * 1024)
  }

  // Up to three providers at once, only one request per provider. Never
  // recheck settled rows or follow a server-supplied link. Remaining rows
  // can be inspected by a later, explicit action.
  async inspect(rows: SearchRow[], update: (row: SearchRow, health: SearchHealth) => void,
    publish: (count: number) => void): Promise<void> {
    if (!this.until) this.until = Date.now() + 12000
    let i = 0
    while (!this.stopped && i < rows.length) {
      const batch = rows[i].batch
      const groups = new Map<string, ProbeJob[]>()
      while (i < rows.length && rows[i].batch === batch) {
        const row = rows[i++]
        if (row.health !== SearchHealth.Unchecked) continue
        const probe = probeFor(row)
        if (!probe) {
          update(row, SearchHealth.Unknown)
        } else if (this.remaining && !this.blocked.has(probe.provider)) {
          const group: ProbeJob[] = groups.get(probe.provider) ?? []
          group.push({ probe, row })
          groups.set(probe.provider, group)
          this.remaining--
        }
      }
      const queue: ProbeJob[][] = Array.from(groups.values())
      const worker = async (): Promise<void> => {
        while (!this.stopped && queue.length) {
          const group = queue.shift()
          if (!group) return
          for (const job of group) {
            const probe = job.probe
            const timeout = Math.min(4000, this.until - Date.now())
            if (this.stopped || timeout < 500 || this.blocked.has(probe.provider)) break
            let health = SearchHealth.Unknown
            try {
              const query: Query = { url: probe.endpoint, post: false, data: '', timeout }
              const text = await this.fetch(query, 128 * 1024, probe.headers)
              if (this.stopped) return
              health = probeResult(probe.provider, text)
            } catch (error) {
              if ((error as Error).message === 'limited') this.blocked.add(probe.provider)
            }
            if (this.stopped) return
            update(job.row, health)
          }
        }
      }
      const workers: Promise<void>[] = []
      const count = Math.min(3, queue.length)
      for (let n = 0; n < count; n++) workers.push(worker())
      await Promise.all(workers)
      if (!this.stopped) publish(i)
    }
  }

  private async one(rule: Source, term: string, page: number): Promise<SearchHit[]> {
    const response = await this.fetch(queryFor(rule, term, page), 1024 * 1024)
    if (rule.search.response?.transform === 'base64Decode') {
      const bytes = new util.Base64Helper().decodeSync(response.trim())
      return hits(rule, util.TextDecoder.create('utf-8').decodeToString(bytes))
    }
    return hits(rule, response)
  }

  async run(jobs: SearchJob[], term: string,
    onRow: (job: SearchJob, rows: SearchHit[], success: boolean) => void): Promise<void> {
    const queue = jobs.slice()
    const workers: Promise<void>[] = []
    const worker = async (): Promise<void> => {
      while (queue.length > 0 && !this.stopped) {
        const job = queue.shift()
        if (!job) return
        const row = job.source
        const page = job.page
        let rows: SearchHit[] = []
        let success = false
        try {
          rows = await this.one(row, term, page)
          if (!this.stopped && rows.length === 0 && row.search.retryOnEmpty) {
            await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), 900) })
            if (!this.stopped) rows = await this.one(row, term, page)
          }
          success = true
        } catch {}
        if (!this.stopped) onRow(job, rows, success)
      }
    }
    for (let i = 0; i < Math.min(jobs.length, 4); i++) workers.push(worker())
    await Promise.all(workers)
  }
}
