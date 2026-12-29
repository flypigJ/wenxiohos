import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { SearchJob } from './SearchFlow'
import { hits, Query, queryFor, SearchHit, Source } from './Lookup'

const RULE_GROUP = 'https://raw.githubusercontent.com/gudianxingkongmeng/wenxi-OH/main/rules/search-rules.json'

export class SearchClient {
  private sessions: Set<rcp.Session> = new Set<rcp.Session>()
  private stopped: boolean = false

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

  private async fetch(q: Query, limit: number): Promise<string> {
    if (this.stopped) throw new Error('已停止')
    const session = rcp.createSession()
    this.sessions.add(session)
    try {
      const req = new rcp.Request(q.url)
      req.configuration = {
        transfer: { autoRedirect: false, timeout: { connectMs: 6000, transferMs: q.timeout } }
      }
      req.headers = { 'Accept': 'application/json, text/html, text/plain', 'User-Agent': 'wenxiohos' }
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
