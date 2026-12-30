import { touchFeedback } from '../core/Feedback'
import { accessibility } from '@kit.AccessibilityKit'
import { WindowAppearance } from '../core/WindowAppearance'
import { PlayerChip, PlayerIcon } from './PlayerControls'
import { BoostControl, RateQueue, FIXED_RATES, PLAYER_RATES, boostDefaults, orderedEpisodes,
  preferredRate, resumeAt } from './PlaybackModel'
import { pressLight } from '../core/TouchLight'
import { CloudPlayback } from './CloudPlayback'
import { FolderCaptions, MAX_CAPTION_BYTES } from './FolderCaptions'
import { OnlineReader, privateSource, previewError } from './OnlineReader'
import { avSession } from '@kit.AVSessionKit'
import { saveFrame } from './Capture'
import { Renderer } from './CastProtocol'
import { CastPanel } from './CastPanel'
import { media } from '@kit.MediaKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common, ApplicationStateChangeCallback } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { PiPWindow, window, LengthMetrics } from '@kit.ArkUI'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { CloudMark, DocumentReceipt, DownloadPlayback, SaveOriginal, FolderPlaylist, FolderSource, MediaItem, MediaRefresh, MediaSourceTicket, Caption, clock, extension, mimeOf, parseCaptions,
  captionAt } from './MediaFormat'
import { DocumentPreview, online, openOutside, readBytes, decodeBytes } from './Preview'

export { MediaItem }

interface Track {
  name: string
  index: number
}

const SPEEDS: media.PlaybackSpeed[] = [media.PlaybackSpeed.SPEED_FORWARD_0_25_X,
  media.PlaybackSpeed.SPEED_FORWARD_0_50_X, media.PlaybackSpeed.SPEED_FORWARD_0_75_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_00_X, media.PlaybackSpeed.SPEED_FORWARD_1_25_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_50_X, media.PlaybackSpeed.SPEED_FORWARD_1_75_X,
  media.PlaybackSpeed.SPEED_FORWARD_2_00_X, media.PlaybackSpeed.SPEED_FORWARD_3_00_X]
const PRECISE = deviceInfo.sdkApiVersion >= 20
const RATES: number[] = PRECISE ? PLAYER_RATES : FIXED_RATES
const HOLD_RATES: number[] = boostDefaults(PRECISE)

@Component
export struct MediaPanel {
  @Prop url: string
  @Prop title: string
  @Prop preview: boolean
  @Prop playlist: MediaItem[] = []
  headers: Record<string, string> = {}
  bytes: number = 0
  cloud: boolean = false
  valid: () => boolean = () => true
  refresh?: MediaRefresh
  download?: DownloadPlayback
  folder?: FolderPlaylist
  onCopyText: (content: string) => void = () => {}
  onOriginal?: SaveOriginal
  document?: DocumentReceipt
  @State private reservingOriginal: boolean = false
  @State private originalTasks: number[] = []
  appearance?: WindowAppearance
  private displayId: number = 0
  private controlsTimer: number = -1
  private videoWidth: number = 0
  private videoHeight: number = 0
  @State private autoRotate: boolean = true
  private stopRenewal?: () => void
  private ticketState: 'idle' | 'requesting' | 'deferred' = 'idle'
  private releasing: Promise<void> = Promise.resolve()
  private captionReader?: FolderCaptions
  private sidecars: FolderSource[] = []
  @State private sidecarNames: string[] = []
  @State private captionPage: number = 0
  @State private captionPages: number = 0
  @State private autoCaptions: boolean = true
  @State private autoAvailable: boolean = false
  private pendingAuto: boolean = false
  private automaticRead: boolean = false
  @State private loadingCaption: number = -1
  @State private sidecar: number = -1
  private checkAccount: () => boolean = () => true
  private activeMark?: CloudMark
  private restoringMark: number = 0
  private accountTimer: number = -1
  private expired: boolean = false
  onClose: () => void = () => {}
  onBackReady: (handler: (() => boolean) | undefined) => void = () => {}
  @State private shortPlayer: boolean = false
  @State private sideWidth: number = 0
  @State private currentUrl: string = ''
  @State private currentTitle: string = ''
  @State private casting: Renderer | undefined = undefined
  @State private playing: boolean = false
  @State private ready: boolean = false
  @State private playhead: number = 0
  @State private duration: number = 0
  @State private error: string = ''
  @State private retryAllowed: boolean = true
  @State private speed: number = 1
  @State private holdRate: number = 2
  @State private activeRate: number = 1
  @State private locked: boolean = false
  @State private boostSteps: number[] = []
  @State private hint: string = ''
  @State private currentIndex: number = -1
  @State private episodeOrder: number = 0
  @State private episodeQuery: string = ''
  @State private episodeRows: number[] = []
  @State private autoNext: boolean = false
  @State private resumeEnabled: boolean = true
  @State private selectedAudio: number = -1
  @State private selectedSubtitle: number = -1
  @State private localSubtitle: boolean = false
  @State private integratedSubtitles: boolean = true
  private episodeScroller: Scroller = new Scroller()
  @State private ordered: number[] = []
  private listMounted: boolean = false
  private boost: BoostControl = new BoostControl()
  private rates: RateQueue = new RateQueue()
  private rateTimer: number = -1
  private hintTimer: number = -1
  private fingerDown: boolean = false
  private holding: boolean = false
  private fingerX: number = 0
  private fingerY: number = 0
  private trackChange: number = 0
  @State private intro: number = 0
  @State private outro: number = 0
  @State private nap: number = 0
  @State private panel: string = ''
  @State private caption: string = ''
  @State private subtitleSize: number = 17
  @State private subtitleDelay: number = 0
  @State private subtitleBottom: number = 4
  @State private screenHeight: number = 0
  @State private audioTracks: Track[] = []
  @State private subTracks: Track[] = []
  @State private zoom: number = 1
  @State private showControls: boolean = true
  @State private pipActive: boolean = false
  @State private isAudio: boolean = false
  @State private scrubbing: boolean = false
  private surface: XComponentController = new XComponentController()
  private player?: media.AVPlayer
  private stream?: CloudPlayback
  private session?: avSession.AVSession
  private capturing: boolean = false
  private pip?: PiPWindow.PiPController
  private file?: fs.File
  private prefs?: preferences.Preferences
  private activeWindow?: window.Window
  private captions: Caption[] = []
  private generation: number = 0
  private retryAt: number = 0
  private gone: boolean = false
  private savedAt: number = 0
  private timer: number = -1
  private startZoom: number = 1
  private startTime: number = 0
  private foreground: boolean = true
  private resumeOnShow: boolean = false
  private pipStarting: boolean = false
  private lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      this.foreground = false
      this.pauseHidden()
    },
    onApplicationForeground: () => {
      this.foreground = true
      this.resumeVisible()
    }
  }

  private authorized(): boolean {
    if (this.expired || this.gone) return false
    try { if (this.checkAccount() && (!this.download || this.download.valid())) return true } catch {}
    this.expired = true
    clearInterval(this.accountTimer)
    this.keepOn(false)
    this.generation++
    this.release()
    this.onClose()
    return false
  }

  private hidden(): boolean {
    return !this.foreground && !this.pipActive && !this.pipStarting
  }

  private pauseHidden(): void {
    if (this.gone || !this.hidden()) return
    if (this.ticketState === 'requesting') {
      // Cancellation can settle after a later foreground event. Never reuse that grant.
      this.ticketState = 'deferred'
      this.generation++
    }
    this.cancelRequests()
    this.clearBoost()
    this.cancelScrub()
    if (this.playing || (!this.ready && !this.error)) this.resumeOnShow = true
    this.stream?.suspend()
    this.keepOn(false)
    if (this.playing) this.player?.pause().catch(() => {})
  }

  private resumeVisible(): void {
    if (!this.authorized() || this.hidden() || !this.resumeOnShow || this.error) return
    if (this.ticketState === 'deferred') {
      this.load(this.currentUrl, this.currentTitle, true)
      return
    }
    this.stream?.resume()
    this.startAutoCaptions()
    if (!this.ready || this.playing || !this.player) return
    this.resumeOnShow = false
    this.playCurrent()
  }

  private playCurrent(): void {
    if (!this.authorized() || this.hidden() || !this.player) return
    const serial = this.generation
    this.stream?.resume()
    this.restoreRetry()
    this.player.play().catch(() => {
      if (serial !== this.generation) return
      this.stream?.suspend()
      this.tip('播放失败，请重试')
    })
  }

  aboutToAppear(): void {
    const download = this.download
    const account = this.valid
    const path = this.url
    // Both the player and the loader check the queue grant at the point of
    // use. Only run an additional account check when it is a different guard.
    this.checkAccount = download ? (): boolean => this.download === download && this.url === path &&
      (account === download.valid || account()) : account
    if (!this.authorized()) return
    if (this.download || this.cloud || Object.keys(this.headers).length > 0) {
      this.accountTimer = setInterval(() => { this.authorized() }, 1000)
    }
    this.currentUrl = this.url
    this.currentTitle = this.title
    if (this.preview && !this.download) {
      return
    }
    this.displayId = this.appearance?.enter() ?? 0
    this.onBackReady(() => this.closePanel())
    try { this.context().getApplicationContext().on('applicationStateChange', this.lifecycle) } catch {}
    try {
      this.prefs = preferences.getPreferencesSync(this.context(), { name: 'wenxi_media' })
      this.intro = Number(this.prefs.getSync('intro', 0))
      this.outro = Number(this.prefs.getSync('outro', 0))
      this.speed = preferredRate(Number(this.prefs.getSync('playbackRate', 0)),
        Number(this.prefs.getSync('speed', 2)), PRECISE)
      const hold = Number(this.prefs.getSync('holdRate', 2))
      this.holdRate = HOLD_RATES.includes(hold) ? hold : 2
      const order = Number(this.prefs.getSync('episodeOrder', 0))
      this.episodeOrder = order === 1 || order === 2 ? order : 0
      this.resumeEnabled = this.prefs.getSync('resumeEnabled', true) === true
      this.autoRotate = this.prefs.getSync('autoRotate', true) === true
      this.autoCaptions = this.prefs.getSync('autoCaptions', true) === true
      const size = Number(this.prefs.getSync('subtitleSize', 17))
      if (Number.isInteger(size) && size >= 12 && size <= 36) this.subtitleSize = size
      const bottom = Number(this.prefs.getSync('subtitleBottom', 4))
      if (Number.isInteger(bottom) && bottom >= 0 && bottom <= 40) this.subtitleBottom = bottom
    } catch (_) {}
    this.activeRate = this.speed
    if (!this.download && this.cloud && this.folder) {
      this.currentIndex = this.folder.initial
      this.reorder(this.episodeOrder)
    } else if (!this.download && !this.cloud && !Object.keys(this.headers).length) {
      this.currentIndex = this.playlist.findIndex((item: MediaItem) => item.url === this.url)
      this.reorder(this.episodeOrder)
    }
    window.getLastWindow(this.context()).then((w: window.Window) => {
      if (!this.gone) {
        this.activeWindow = w
        this.keepOn(this.playing)
      }
    }).catch(() => {})
  }

  aboutToDisappear(): void {
    this.gone = true
    this.appearance?.leave(this.displayId)
    this.displayId = 0
    this.onBackReady(undefined)
    clearInterval(this.accountTimer)
    this.cancelScrub()
    if (!this.preview || this.download) {
      try { this.context().getApplicationContext().off('applicationStateChange', this.lifecycle) } catch {}
    }
    this.generation++
    this.persist(this.playhead)
    this.keepOn(false)
    clearTimeout(this.timer)
    if (this.pip !== undefined) {
      this.pip.off('stateChange')
      this.pip.off('controlPanelActionEvent')
      if (this.pipActive) {
        this.pip.stopPiP().catch(() => {})
      }
    }
    this.release()
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private tip(text: string): void {
    if (!this.gone) {
      this.getUIContext().getPromptAction().showToast({ message: text })
    }
  }

  private async saveOriginal(document?: DocumentReceipt): Promise<void> {
    const index = this.currentIndex
    if (!this.onOriginal || this.reservingOriginal || !this.cloud || this.download ||
      this.originalTasks.includes(index) || !this.authorized()) return
    this.reservingOriginal = true
    try {
      const accepted = await this.onOriginal(index, document)
      if (!this.gone && accepted) this.originalTasks = this.originalTasks.concat([index])
      else if (!accepted) this.tip('未能加入下载，请返回目录检查文件和账号')
    } catch { this.tip('未能获取原文件，请返回目录重试') }
    finally { if (!this.gone) this.reservingOriginal = false }
  }

  private autoHideControls(): void {
    clearTimeout(this.controlsTimer)
    if (!this.playing || !this.ready || this.isAudio || this.panel || !this.showControls || this.hidden() ||
      this.gone || this.error || this.pipActive || this.pipStarting) return
    this.controlsTimer = setTimeout(() => {
      if (!this.playing || !this.ready || this.panel || this.error || this.gone || this.hidden() ||
        this.fingerDown || this.holding || this.scrubbing || this.pipActive || this.pipStarting) return
      try {
        if (canIUse('SystemCapability.BarrierFree.Accessibility.Vision') && accessibility.isScreenReaderOpenSync()) return
      } catch {}
      this.setControls(false)
    }, 3000)
  }

  private setControls(visible: boolean): void {
    this.showControls = visible
    this.appearance?.controls(this.displayId, visible)
    this.autoHideControls()
  }

  private videoSize(width: number, height: number): void {
    if (width > 0 && height > 0) {
      this.videoWidth = width
      this.videoHeight = height
    }
    this.appearance?.video(this.displayId, this.autoRotate && !this.isAudio, this.videoWidth, this.videoHeight)
  }

  private keepOn(enabled: boolean): void {
    if (!enabled && this.error && !this.gone) this.setControls(true)
    this.activeWindow?.setWindowKeepScreenOn(enabled).catch(() => {})
  }

  private protectedMedia(): boolean {
    return this.download !== undefined || this.cloud || (online(this.currentUrl) && privateSource(this.currentUrl, this.headers, this.cloud))
  }

  // A preference key must never contain address parameters or a user's playback token.
  private progressKey(): string {
    if (this.protectedMedia()) return 'private-media'
    return this.itemKey(this.currentTitle, this.currentUrl)
  }

  private itemKey(title: string, url: string): string {
    const source = title + '|' + url.split('?')[0].split('#')[0]
    let hash: number = 0
    for (let i = 0; i < source.length; i++) {
      hash = (31 * hash + source.charCodeAt(i)) | 0
    }
    return 'p' + hash.toString()
  }

  private persist(value: number): void {
    if (this.preview || !this.ready) return
    // Persist the episode bound to the current decoder, not the index a tap
    // has just selected. Early zero-time events must not erase a pending seek.
    if (this.cloud && !this.download && this.activeMark && this.resumeEnabled && !this.expired && !this.restoringMark) {
      try { if (this.checkAccount()) this.activeMark.write(value, this.duration) } catch {}
    }
    if (this.prefs === undefined) return
    try {
      if (this.resumeEnabled && !this.protectedMedia()) {
        this.prefs.putSync(this.progressKey(), resumeAt(value, this.duration))
      }
      this.prefs.putSync('playbackRate', this.speed)
      this.prefs.putSync('holdRate', this.holdRate)
      this.prefs.putSync('episodeOrder', this.episodeOrder)
      this.prefs.putSync('resumeEnabled', this.resumeEnabled)
      this.prefs.putSync('autoRotate', this.autoRotate)
      this.prefs.putSync('autoCaptions', this.autoCaptions)
      this.prefs.putSync('subtitleSize', this.subtitleSize)
      this.prefs.putSync('subtitleBottom', this.subtitleBottom)
      this.prefs.putSync('intro', this.intro)
      this.prefs.putSync('outro', this.outro)
      this.prefs.flush().catch(() => {})
    } catch (_) {}
  }

  private async captureFrame(): Promise<void> {
    if (this.capturing || this.protectedMedia() || online(this.currentUrl) || !this.authorized()) {
      return
    }
    this.capturing = true
    try {
      if (await saveFrame(this.context(), this.currentUrl, this.playhead)) {
        this.tip('已保存当前附近的关键帧')
      }
    } catch (_) {
      this.tip('当前文件无法提取或保存画面')
    } finally {
      this.capturing = false
    }
  }

  private hasEpisodes(): boolean {
    if (this.download || this.preview || this.currentIndex < 0 || this.playlist.length < 2) return false
    return this.cloud ? !!this.folder : !Object.keys(this.headers).length
  }

  private reorder(order: number): void {
    this.episodeOrder = order
    this.ordered = orderedEpisodes(this.playlist.map((item: MediaItem) => item.title), order)
    this.searchEpisodes(this.episodeQuery)
  }

  private searchEpisodes(value: string): void {
    this.episodeQuery = value
    const key = value.trim().toLowerCase()
    this.episodeRows = key.length ? this.ordered.filter((i: number) =>
      this.playlist[i].title.toLowerCase().includes(key)) : this.ordered.slice()
    if (this.listMounted) this.focusEpisode()
  }

  private focusEpisode(): void {
    const index = this.episodeRows.indexOf(this.currentIndex)
    if (this.episodeRows.length > 0) {
      this.episodeScroller.scrollToIndex(Math.max(0, index), false, index < 0 ? ScrollAlign.START : ScrollAlign.CENTER)
    }
  }

  private episodeProgress(index: number): string {
    if (this.currentIndex === index) return this.playing ? '播放中' : clock(this.playhead)
    const item = this.playlist[index]
    if (!this.resumeEnabled || !item) return ''
    try {
      if (this.cloud && !this.download) {
        const position = this.folder?.progress?.(index)?.read() ?? 0
        return position ? clock(position) : ''
      }
      if (privateSource(item.url, this.headers, this.cloud)) return ''
      const last = Number(this.prefs?.getSync(this.itemKey(item.title, item.url), 0) ?? 0)
      return last > 0 ? clock(last) : ''
    } catch { return '' }
  }

  private adjacent(step: number): number {
    if (!this.hasEpisodes()) return -1
    const index = this.ordered.indexOf(this.currentIndex)
    return index < 0 ? -1 : this.ordered[index + step] ?? -1
  }

  private chooseEpisode(index: number): void {
    if (!this.hasEpisodes() || !this.authorized() || this.hidden()) return
    const next = this.playlist[index]
    if (!next) return
    if (this.cloud && (next.url || this.folder?.episode(index)?.title !== next.title)) return
    this.closePanel()
    if (this.currentIndex === index) return
    this.currentIndex = index
    this.load(next.url, next.title)
  }

  private stepEpisode(step: number): void {
    this.chooseEpisode(this.adjacent(step))
  }

  private async bindSession(serial: number): Promise<void> {
    let current: avSession.AVSession | undefined
    try {
      current = await avSession.createAVSession(this.context(), 'Wenxi', this.isAudio ? 'audio' : 'video')
      if (serial !== this.generation) {
        await current.destroy()
        return
      }
      current.on('play', () => {
        if (this.generation === serial && !this.playing) {
          this.toggle()
        }
      })
      current.on('pause', () => {
        if (this.generation === serial && this.playing) {
          this.toggle()
        }
      })
      current.on('seek', (ms: number) => {
        if (this.generation === serial) {
          this.seek(ms)
        }
      })
      if (this.hasEpisodes()) {
        current.on('playNext', () => {
          if (this.generation === serial) {
            this.stepEpisode(1)
          }
        })
        current.on('playPrevious', () => {
          if (this.generation === serial) {
            this.stepEpisode(-1)
          }
        })
      }
      await current.setAVMetadata({ assetId: this.progressKey(), title: this.protectedMedia() ? '媒体播放' : this.currentTitle, duration: this.duration })
      await current.activate()
      if (serial !== this.generation) {
        await current.destroy()
        return
      }
      this.session = current
      this.syncSession()
    } catch (_) {
      await current?.destroy().catch(() => {})
    }
  }

  private syncSession(): void {
    this.session?.setAVPlaybackState({
      state: this.playing ? avSession.PlaybackState.PLAYBACK_STATE_PLAY : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      speed: this.activeRate,
      position: { elapsedTime: Math.floor(this.playhead), updateTime: Date.now() }
    }).catch(() => {})
  }

  private cancelRequests(): void {
    const stop = this.stopRenewal
    this.stopRenewal = undefined
    try { stop?.() } catch {}
    this.cancelCaptions()
  }

  private async releasePlayer(old?: media.AVPlayer, handle?: fs.File): Promise<void> {
    if (old) {
      try { await old.release() } catch {}
    }
    if (handle) {
      try { await fs.close(handle) } catch {}
    }
  }

  private async destroySession(previous?: avSession.AVSession): Promise<void> {
    if (previous) {
      try { await previous.destroy() } catch {}
    }
  }

  private release(): Promise<void> {
    this.cancelRequests()
    clearTimeout(this.controlsTimer)
    clearTimeout(this.rateTimer)
    clearTimeout(this.hintTimer)
    this.rates.reset()
    this.boost.reset()
    this.holding = false
    this.fingerDown = false
    this.activeRate = this.speed
    this.locked = false
    this.hint = ''
    this.boostSteps = []
    const previousSession = this.session
    this.session = undefined
    this.stream?.close()
    this.stream = undefined
    const old = this.player
    const handle = this.file
    this.player = undefined
    this.file = undefined
    // A later tap can arrive while the old session is still being destroyed.
    // Start releasing audio immediately and join that same work on every tap.
    if (old || handle || previousSession) {
      this.releasing = Promise.all([this.releasePlayer(old, handle), this.destroySession(previousSession)]).then(() => {})
    }
    return this.releasing
  }

  private async load(path: string, name: string, retry: boolean = false): Promise<void> {
    if (retry && ((!this.error && this.ticketState !== 'deferred') || !this.retryAllowed)) return
    if (!this.authorized()) return
    // The empty URL is an unplayable placeholder. Only an authorized resolver
    // for the selected row can supply its content, including on retry.
    const episode = !path && this.cloud && !this.download ? this.folder?.episode(this.currentIndex) : undefined
    if (!path && (!episode || episode.title !== name)) return
    if (!episode && (this.download || this.cloud || Object.keys(this.headers).length > 0) && path !== this.url) return
    if (path && this.cloud && this.folder && this.currentIndex !== this.folder.initial) return
    const serial = ++this.generation
    const download = this.download
    const refresh = episode ? episode.refresh : retry && !download && this.cloud && online(path) ? this.refresh : undefined
    this.cancelScrub()
    // Preserve a failed seek across unsuccessful manual attempts, in memory only.
    this.retryAt = retry && (refresh || download) ? this.playhead || this.retryAt : 0
    this.persist(this.playhead)
    this.activeMark = this.cloud && !download ? this.folder?.progress?.(this.currentIndex) : undefined
    this.restoringMark = 0
    this.ready = false
    this.playing = false
    this.keepOn(false)
    this.resumeOnShow = this.hidden()
    this.ticketState = refresh ? (this.resumeOnShow ? 'deferred' : 'requesting') : 'idle'
    this.currentUrl = path
    this.currentTitle = name
    this.isAudio = mimeOf(extension(name, path)).startsWith('audio/')
    this.videoWidth = 0
    this.videoHeight = 0
    if (this.isAudio) this.videoSize(0, 0)
    this.playhead = 0
    this.duration = 0
    this.zoom = 1
    this.savedAt = 0
    this.error = ''
    this.retryAllowed = true
    this.panel = ''
    this.caption = ''
    this.setControls(true)
    this.captions = []
    this.audioTracks = []
    this.subTracks = []
    this.trackChange++
    this.selectedAudio = -1
    this.selectedSubtitle = -1
    this.localSubtitle = false
    this.sidecar = -1
    if (!retry) this.subtitleDelay = 0
    this.pendingAuto = false
    this.sidecars = this.cloud && !download && this.folder ? this.folder.subtitles(this.currentIndex) : []
    this.autoAvailable = this.sidecars[0]?.automatic === true && !this.isAudio
    this.captionPages = Math.ceil(this.sidecars.length / 16)
    this.showCaptionPage(0)
    this.integratedSubtitles = true
    await this.release()
    if (serial !== this.generation || this.ticketState === 'deferred' || !this.authorized()) {
      return
    }
    try {
      let ticket: MediaSourceTicket
      if (refresh) {
        const current = (): boolean => serial === this.generation && !this.hidden() && this.authorized()
        try {
          ticket = await OnlineReader.renew(refresh, current, episode ? episode.bytes : this.bytes, (cancel: () => void) => {
            if (current()) this.stopRenewal = cancel
            else cancel()
          })
        } finally {
          if (serial === this.generation) {
            this.stopRenewal = undefined
            this.ticketState = 'idle'
          }
        }
        if (!current()) throw new Error('cancelled')
      } else {
        if (episode) throw new Error('denied')
        ticket = { url: path, headers: this.headers, bytes: this.bytes }
      }
      const p = await media.createAVPlayer()
      if (serial !== this.generation || !this.authorized()) {
        await p.release()
        return
      }
      this.player = p
      if (deviceInfo.sdkApiVersion >= 20) {
        p.on('playbackRateDone', (rate: number) => { this.acknowledgeRate(serial, rate) })
      } else {
        p.on('speedDone', (speed: number) => {
          const index = SPEEDS.indexOf(speed as media.PlaybackSpeed)
          if (index >= 0) this.acknowledgeRate(serial, FIXED_RATES[index])
        })
      }
      p.on('error', (e: BusinessError) => {
        if (serial === this.generation) {
          if (!this.error) this.error = this.protectedMedia() ? '播放失败，请重新打开文件或检查媒体格式' :
            '无法播放，请检查链接和格式（' + e.code.toString() + '）'
          this.stream?.close()
          this.playing = false
          this.ready = false
          this.keepOn(false)
        }
      })
      p.on('stateChange', (state: media.AVPlayerState) => {
        if (serial === this.generation && !this.error) {
          this.onState(p, state, serial).catch(() => {
            if (serial === this.generation) {
              if (!this.error) this.error = '无法准备媒体，请重试'
              this.stream?.close()
              this.playing = false
              this.ready = false
              this.keepOn(false)
            }
          })
        }
      })
      p.on('videoSizeChange', (width: number, height: number) => {
        if (serial === this.generation && !this.error && !this.isAudio) this.videoSize(width, height)
      })
      p.on('timeUpdate', (ms: number) => {
        if (serial !== this.generation || this.scrubbing || !this.ready || !this.authorized()) {
          return
        }
        this.playhead = Math.max(0, ms)
        if (this.captions.length > 0) {
          this.caption = captionAt(this.captions, ms - this.subtitleDelay)
        }
        if (Date.now() - this.savedAt > 10000) {
          this.persist(ms)
          this.savedAt = Date.now()
        }
        if (this.outro > 0 && this.duration > (this.intro + this.outro + 1) * 1000 &&
          ms >= this.duration - this.outro * 1000 && this.playing) {
          this.finish()
        }
      })
      p.on('seekDone', (ms: number) => {
        if (serial !== this.generation) return
        if (p.state === 'paused') this.stream?.suspend()
        if (this.scrubbing || !this.ready || ms < 0 || !Number.isFinite(ms)) return
        if (this.restoringMark > 0 && ms === this.restoringMark) this.showHint('已续播至 ' + clock(ms))
        this.restoringMark = 0
        this.playhead = ms
        if (this.captions.length) this.caption = captionAt(this.captions, ms - this.subtitleDelay)
        this.syncSession()
        this.persist(ms)
      })
      p.on('subtitleUpdate', (item: media.SubtitleInfo) => {
        if (serial === this.generation && this.integratedSubtitles) {
          this.caption = item.text ?? ''
        }
      })
      if (download || this.protectedMedia()) {
        const stream = new CloudPlayback(ticket.url, ticket.headers, ticket.bytes, extension(name, path),
          (reason: string, retryable: boolean = true) => {
            if (serial === this.generation) {
              this.error = reason
              this.retryAllowed = retryable
              this.ready = false
              this.playing = false
              this.keepOn(false)
            }
          }, this.checkAccount, download)
        this.stream = stream
        if (this.hidden()) stream.suspend()
        await p.setMediaSource(stream.source())
      } else if (online(path)) {
        p.url = path
      } else {
        const handle = await fs.open(path, fs.OpenMode.READ_ONLY)
        if (serial !== this.generation) {
          await fs.close(handle)
          return
        }
        this.file = handle
        p.fdSrc = { fd: handle.fd }
      }
    } catch (error) {
      if (serial === this.generation) {
        this.stream?.close()
        if (!this.error) this.error = download ? '暂时无法播放，请稍后重试' :
          this.protectedMedia() ? previewError((error as Error).message) :
          '媒体无法打开，请检查文件或访问权限'
      }
    }
  }

  private restoreRetry(): void {
    if (!this.ready || !this.retryAt || this.hidden()) return
    const position = this.retryAt
    this.retryAt = 0
    if (position > 0 && position < this.duration) {
      if (!this.seek(position)) {
        // A non-seekable stream cannot confirm the old progress. Do not
        // overwrite it with initial zero events from this decoder.
        this.restoringMark = 0
        this.activeMark = undefined
      } else if (!this.activeMark) this.showHint('已续播至 ' + clock(position))
    }
  }

  private async onState(p: media.AVPlayer, state: media.AVPlayerState, serial: number): Promise<void> {
    if (state === 'initialized') {
      if (!this.isAudio) {
        p.surfaceId = this.surface.getXComponentSurfaceId()
      }
      await p.prepare()
    } else if (state === 'prepared') {
      this.duration = Math.max(0, p.duration)
      this.ready = true
      if (!this.authorized()) return
      if (!this.isAudio) {
        try { this.videoSize(p.width, p.height) } catch {}
      }
      const saved = !this.resumeEnabled ? 0 : this.protectedMedia() ?
        this.activeMark?.read(this.duration) ?? 0 : resumeAt(Number(this.prefs?.getSync(this.progressKey(), 0) ?? 0), this.duration)
      const start = Math.max(this.intro * 1000, saved)
      if (this.activeMark && saved && !this.retryAt && start < this.duration - 2000) {
        // restoreRetry also handles a player prepared while backgrounded.
        this.retryAt = start
      }
      if (this.activeMark && this.retryAt > 0 && this.retryAt < this.duration) this.restoringMark = this.retryAt
      if (this.retryAt) this.restoreRetry()
      else if (start > 0 && start < this.duration - 2000) {
        if (this.seek(start) && saved === start) this.showHint('已续播至 ' + clock(saved))
      }
      this.readTracks(p, serial)
      this.bindSession(serial)
      if (this.hidden()) {
        this.resumeOnShow = true
        this.stream?.suspend()
      } else {
        this.resumeOnShow = false
        await p.play()
      }
    } else if (state === 'playing' || state === 'paused' || state === 'completed') {
      this.playing = state === 'playing'
      if (this.hidden() && this.playing) {
        this.pauseHidden()
        return
      }
      if (this.playing) {
        if (!this.authorized()) return
        this.resumeOnShow = false
        this.stream?.resume()
      } else {
        this.stream?.suspend()
      }
      this.keepOn(this.playing)
      if (this.playing) this.autoHideControls()
      else this.setControls(true)
      this.syncSession()
      if (this.playing) this.updateRate()
      else this.clearBoost()
      if (this.pipActive) {
        this.pip?.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
          this.playing ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE)
      }
      if (state === 'completed') {
        this.finish()
      } else if (state === 'paused') {
        this.persist(this.playhead)
        this.resumeVisible()
      }
    }
  }

  private async readTracks(p: media.AVPlayer, serial: number): Promise<void> {
    try {
      const change = this.trackChange
      const tracks = await p.getTrackDescription()
      if (serial !== this.generation) {
        return
      }
      for (let info of tracks) {
        const type = Number(info[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE])
        const index = Number(info[media.MediaDescriptionKey.MD_KEY_TRACK_INDEX])
        const language = String(info[media.MediaDescriptionKey.MD_KEY_LANGUAGE] ?? '')
        if (type === media.MediaType.MEDIA_TYPE_AUD) {
          this.audioTracks.push({ name: '音轨 ' + (this.audioTracks.length + 1).toString() + ' ' + language, index: index })
        } else if (type === media.MediaType.MEDIA_TYPE_SUBTITLE) {
          this.subTracks.push({ name: '字幕 ' + (this.subTracks.length + 1).toString() + ' ' + language, index: index })
        }
      }
      const selected = await p.getSelectedTracks()
      if (serial !== this.generation || change !== this.trackChange) return
      this.selectedAudio = this.audioTracks.find((track: Track) => selected.includes(track.index))?.index ?? -1
      this.selectedSubtitle = this.subTracks.find((track: Track) => selected.includes(track.index))?.index ?? -1
      this.pendingAuto = true
      this.startAutoCaptions()
    } catch (_) {}
  }

  private async selectTrack(index: number, subtitle: boolean): Promise<void> {
    if (!this.player || !this.ready) return
    if (subtitle) {
      this.pendingAuto = false
      this.cancelCaptions()
    }
    const serial = this.generation
    const change = ++this.trackChange
    try {
      if (index !== (subtitle ? this.selectedSubtitle : this.selectedAudio)) await this.player.selectTrack(index)
      if (serial !== this.generation || change !== this.trackChange) return
      if (subtitle) {
        this.selectedSubtitle = index
        this.integratedSubtitles = true
        this.localSubtitle = false
        this.sidecar = -1
        this.captions = []
        this.caption = ''
      } else this.selectedAudio = index
    } catch {
      if (serial === this.generation) this.tip(subtitle ? '字幕切换失败' : '音轨切换失败')
    }
  }

  private finish(): void {
    this.cancelScrub()
    this.clearBoost()
    this.restoringMark = 0
    this.playhead = 0
    this.persist(0)
    const index = this.adjacent(1)
    const next = this.playlist[index]
    if (this.autoNext && next && !this.hidden() && this.authorized() &&
      (this.cloud && !!this.folder && !next.url ||
        !this.protectedMedia() && !privateSource(next.url, this.headers, false))) {
      this.chooseEpisode(index)
      return
    }
    if (this.playing) {
      this.playing = false
      this.player?.pause().catch(() => {})
      this.seek(0)
    }
    this.syncSession()
    this.setControls(true)
  }

  private toggle(): void {
    if (!this.ready || !this.player || this.hidden() || !this.authorized()) return
    this.resumeOnShow = false
    if (this.playing) {
      this.clearBoost()
      const serial = this.generation
      this.stream?.suspend()
      this.player.pause().catch(() => {
        if (serial !== this.generation) return
        if (!this.hidden()) this.stream?.resume()
        this.tip('暂停失败')
      })
    } else this.playCurrent()
  }

  private seek(ms: number): boolean {
    if (!this.player || this.duration <= 0 || !this.ready || this.hidden() || !this.authorized()) return false
    this.stream?.resume()
    const target = Math.max(0, Math.min(this.duration, Math.floor(ms)))
    try { this.player.seek(target) } catch (_) { this.tip('当前媒体不支持跳转'); return false }
    this.playhead = target
    this.syncSession()
    return true
  }

  private updateRate(): void {
    this.locked = this.boost.locked
    this.activeRate = this.boost.rate || this.speed
    if (!this.ready || !this.player) return
    this.submitRate(this.rates.request(this.activeRate))
  }

  private submitRate(rate: number): void {
    if (!rate || !this.player || !this.ready) return
    const serial = this.generation
    try {
      clearTimeout(this.rateTimer)
      // Certain decoders don't emit speedDone for an unchanged rate.
      this.rateTimer = setTimeout(() => { this.verifyRate(serial, rate) }, 700)
      if (deviceInfo.sdkApiVersion >= 20) this.player.setPlaybackRate(rate)
      else this.player.setSpeed(SPEEDS[FIXED_RATES.indexOf(rate)])
      this.syncSession()
    } catch {
      this.rejectRate(this.rates.applied)
    }
  }

  private rejectRate(actual: number): void {
    clearTimeout(this.rateTimer)
    this.rates.reset(actual)
    this.boost.reset()
    this.locked = false
    this.hideHint()
    this.activeRate = actual
    this.syncSession()
    this.tip('当前媒体不支持此倍速')
  }

  private async verifyRate(serial: number, rate: number): Promise<void> {
    if (serial !== this.generation || !this.ready || !this.player || !this.rates.waitingFor(rate)) return
    if (deviceInfo.sdkApiVersion >= 23) {
      try {
        const actual = await this.player.getPlaybackRate()
        if (serial !== this.generation || !this.ready || !this.rates.waitingFor(rate)) return
        if (actual > 0 && actual !== rate) {
          if (this.activeRate === rate) this.rejectRate(actual)
          else {
            this.rates.reset(actual)
            this.updateRate()
          }
          return
        }
      } catch {}
    }
    this.acknowledgeRate(serial, rate)
  }

  private acknowledgeRate(serial: number, rate: number): void {
    if (serial !== this.generation || !this.ready || !this.rates.waitingFor(rate)) return
    clearTimeout(this.rateTimer)
    this.submitRate(this.rates.acknowledge(rate))
  }

  private hideHint(): void {
    clearTimeout(this.hintTimer)
    this.hint = ''
    this.boostSteps = []
  }

  private showHint(text: string): void {
    clearTimeout(this.hintTimer)
    this.hint = text
    this.boostSteps = this.boost.active ? this.boost.visibleSteps() : []
    this.hintTimer = setTimeout(() => this.hideHint(), 1200)
  }

  private clearBoost(): void {
    const changed = this.boost.rate > 0
    this.boost.reset()
    this.hideHint()
    if (changed) this.updateRate()
  }

  private beginHold(): void {
    if (!this.fingerDown || !this.playing || !this.ready || this.hidden() || this.scrubbing ||
      this.pipActive || this.error.length || !this.authorized()) return
    this.holding = true
    this.boost.begin(this.fingerX, this.fingerY, this.holdRate, PRECISE)
    this.updateRate()
    if (!this.boost.active) return
    this.showHint(this.locked ? '已锁定，下滑取消' : '横滑调速，上滑锁定')
    touchFeedback()
  }

  private endHold(cancelled: boolean): void {
    if (!this.boost.active) return
    this.boost.release(cancelled)
    this.updateRate()
    if (!this.locked) this.hideHint()
  }

  // Observe only the render surface. Native sliders and the control bar are
  // siblings. Raw movement is used only after LongPress wins the gesture group.
  private screenTouch(event: TouchEvent): void {
    if (event.type === TouchType.Cancel || event.touches.length > 1) {
      this.fingerDown = false
      this.endHold(true)
      this.cancelScrub()
      return
    }
    if (event.type === TouchType.Up || !event.touches.length) {
      this.fingerDown = false
      this.endHold(false)
      return
    }
    if (event.type === TouchType.Down) {
      this.fingerDown = true
      this.holding = false
    }
    if (!this.fingerDown) return
    this.fingerX = event.touches[0].windowX
    this.fingerY = event.touches[0].windowY
    if (!this.boost.active) return
    const change = this.boost.move(this.fingerX, this.fingerY)
    if (!change) return
    this.updateRate()
    if (change === 'cancel') this.showHint('已恢复 ' + this.activeRate + '×')
    else this.showHint(this.locked ? '已锁定，下滑取消' : '横滑调速，上滑锁定')
    if (change !== 'rate') touchFeedback()
  }

  private cancelScrub(): void {
    if (!this.scrubbing) return
    this.scrubbing = false
    this.playhead = this.startTime
  }

  private showCaptionPage(page: number): void {
    this.captionPage = Math.max(0, Math.min(page, this.captionPages - 1))
    const start = this.captionPage * 16
    this.sidecarNames = this.sidecars.slice(start, start + 16).map((source: FolderSource) => source.title)
  }

  private captionIndex(index: number): number {
    return this.captionPage * 16 + index
  }

  private changeSubtitleDelay(ms: number): void {
    if (!Number.isFinite(ms)) return
    this.subtitleDelay = Math.min(10000, Math.max(-10000, Math.round(ms / 100) * 100))
    if (this.captions.length) this.caption = captionAt(this.captions, this.playhead - this.subtitleDelay)
  }

  private delayLabel(): string {
    return (this.subtitleDelay > 0 ? '+' : '') + (this.subtitleDelay / 1000).toFixed(1) + ' 秒'
  }

  private startAutoCaptions(): void {
    if (!this.pendingAuto || !this.ready || this.hidden()) return
    this.pendingAuto = false
    if (this.autoAvailable && this.autoCaptions && this.integratedSubtitles && this.selectedSubtitle < 0 &&
      !this.captionReader && !this.localSubtitle && this.sidecar < 0) this.chooseSidecar(0, true)
  }

  private cancelCaptions(): void {
    const previous = this.captionReader
    this.captionReader = undefined
    this.automaticRead = false
    this.loadingCaption = -1
    previous?.close()
  }

  private useCaptions(data: Caption[], index: number): void {
    this.trackChange++
    this.pendingAuto = false
    this.integratedSubtitles = false
    this.sidecar = index
    this.localSubtitle = index === -1 && data.length > 0
    this.captions = data
    this.caption = data.length ? captionAt(data, this.playhead - this.subtitleDelay) : ''
  }

  private async chooseSidecar(index: number, automatic: boolean = false): Promise<void> {
    const item = this.sidecars[index]
    if (!this.cloud || this.download || !this.folder || !item || !this.ready || this.hidden() || !this.authorized()) return
    if (automatic && (index !== 0 || !item.automatic || !this.autoCaptions || this.isAudio ||
      !this.integratedSubtitles || this.selectedSubtitle >= 0 || this.captionReader)) return
    const stop = index === this.loadingCaption
    this.pendingAuto = false
    if (!automatic) this.trackChange++
    this.cancelCaptions()
    if (stop) return
    const reader = new FolderCaptions()
    const serial = this.generation
    const episode = this.currentIndex
    this.captionReader = reader
    this.automaticRead = automatic
    this.loadingCaption = index
    const current = (): boolean => this.captionReader === reader && this.generation === serial &&
      this.currentIndex === episode && this.ready && !this.hidden() && (!automatic || this.autoCaptions) && this.authorized()
    try {
      const read: MediaRefresh = (valid: () => boolean, register?: (cancel: () => void) => void) =>
        item.refresh(valid, register, false)
      const data = await reader.load(read, current, item.bytes)
      if (!current()) return
      this.useCaptions(data, index)
      if (!automatic && this.panel === '字幕') this.closePanel()
    } catch (error) {
      if (!automatic && current() && (error as Error).message !== 'cancelled') this.tip((error as Error).message)
    } finally {
      if (this.captionReader === reader) this.cancelCaptions()
    }
  }

  private async chooseSubtitle(): Promise<void> {
    if (!this.ready || this.hidden() || !this.authorized()) return
    this.pendingAuto = false
    this.cancelCaptions()
    const serial = this.generation
    const change = ++this.trackChange
    const current = (): boolean => serial === this.generation && change === this.trackChange && this.authorized()
    try {
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['字幕|.srt,.vtt,.ass,.ssa']
      const picked = await new picker.DocumentViewPicker(this.context()).select(options)
      if (picked.length > 0 && current()) {
        const bytes = await readBytes(picked[0], MAX_CAPTION_BYTES + 1)
        if (!current()) {
          return
        }
        if (bytes.length > MAX_CAPTION_BYTES) {
          this.tip('请选择 8 MiB 以内的字幕文件')
          return
        }
        const data = parseCaptions(decodeBytes(bytes))
        if (data.length === 0) {
          this.tip('未识别到有效字幕')
          return
        }
        this.useCaptions(data, -1)
        this.closePanel()
      }
    } catch (_) {
      if (current()) this.tip('未载入字幕文件')
    }
  }

  private async pictureInPicture(): Promise<void> {
    this.clearBoost()
    try {
      if (!PiPWindow.isPiPEnabled() || this.isAudio) {
        this.tip('当前设备或媒体不支持画中画')
        return
      }
      if (this.pip === undefined) {
        const instance = await PiPWindow.create({
          context: this.context(), componentController: this.surface,
          templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
          contentWidth: this.player?.width || 1280, contentHeight: this.player?.height || 720
        })
        if (this.gone) {
          return
        }
        this.pip = instance
        instance.on('stateChange', (state: PiPWindow.PiPState) => {
          this.pipStarting = state === PiPWindow.PiPState.ABOUT_TO_START
          this.pipActive = state === PiPWindow.PiPState.STARTED
          if (state === PiPWindow.PiPState.STOPPED) this.pauseHidden()
        })
        instance.on('controlPanelActionEvent', (action: PiPWindow.PiPActionEventType) => {
          if (action === 'playbackStateChanged') {
            this.toggle()
          } else if (action === 'fastForward' || action === 'fastBackward') {
            this.seek(this.playhead + (action === 'fastForward' ? 15000 : -15000))
          }
        })
      }
      if (this.pipActive) {
        await this.pip.stopPiP()
      } else {
        this.pipStarting = true
        await this.pip.startPiP()
      }
    } catch (_) {
      this.pipStarting = false
      this.pauseHidden()
      this.tip('画中画切换失败，请检查系统权限')
    }
  }

  private schedule(minutes: number): void {
    clearTimeout(this.timer)
    this.nap = minutes
    if (minutes > 0) {
      this.timer = setTimeout(() => {
        if (this.playing) {
          this.toggle()
        }
        this.nap = 0
      }, minutes * 60000)
    }
    this.tip(minutes > 0 ? minutes.toString() + ' 分钟后暂停' : '定时已关闭')
  }

  private flip(name: string): void {
    this.panel = this.panel === name ? '' : name
    this.autoHideControls()
    if (this.panel === '选集') this.searchEpisodes('')
  }

  private closePanel(): boolean {
    if (!this.panel) return false
    this.panel = ''
    this.autoHideControls()
    return true
  }

  private resizePlayer(area: Area): void {
    const width = Number(area.width)
    const height = Number(area.height)
    if (!(width > 0 && height > 0)) return
    this.shortPlayer = height < 520
    this.sideWidth = width >= 640 && (width > height || width >= 840) ?
      Math.min(384, Math.max(292, Math.round(width * 0.41))) : 0
  }

  @Builder
  private timeline() {
    Row({ space: 10 }) {
      Text(clock(this.playhead)).fontSize(12).fontColor('#D6D6DA')
      Slider({ value: this.playhead, min: 0, max: Math.max(1, this.duration), step: 1 }).layoutWeight(1)
        .selectedColor('#82A8FF').trackColor('#434348').blockColor('#FFFFFF').blockSize({ width: 14, height: 14 })
        .enabled(this.duration > 0 && this.ready)
        .onChange((value: number, mode: SliderChangeMode) => {
          if (!this.scrubbing) this.startTime = this.playhead
          this.scrubbing = mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving
          this.playhead = value
          if (!this.scrubbing) this.seek(value)
        })
      Text(clock(this.duration)).fontSize(12).fontColor('#D6D6DA')
    }.width('100%')
  }

  @Builder
  private transport() {
    Row({ space: 10 }) {
      if (this.hasEpisodes()) {
        PlayerIcon({ label: '上一集', glyph: $r('sys.symbol.backward_end_fill'),
          available: this.adjacent(-1) >= 0, action: () => this.stepEpisode(-1) })
      }
      PlayerIcon({ label: '后退 10 秒', glyph: $r('sys.symbol.gobackward_10'),
        available: this.duration > 0, action: () => { this.seek(this.playhead - 10000) } })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph(this.playing ? $r('sys.symbol.pause') : $r('sys.symbol.play_fill')).fontSize(24).fontColor([Color.Black])
      }.attributeModifier(pressLight).height(52).width(52).backgroundColor(Color.White)
        .accessibilityText(this.playing ? '暂停' : '播放').onClick(() => this.toggle())
      PlayerIcon({ label: '前进 10 秒', glyph: $r('sys.symbol.goforward_10'),
        available: this.duration > 0, action: () => { this.seek(this.playhead + 10000) } })
      if (this.hasEpisodes()) {
        PlayerIcon({ label: '下一集', glyph: $r('sys.symbol.forward_end_fill'),
          available: this.adjacent(1) >= 0, action: () => this.stepEpisode(1) })
      }
    }.justifyContent(FlexAlign.Center).enabled(this.ready)
  }

  @Builder
  private toolsRow() {
    Scroll() {
      Row({ space: 6 }) {
        PlayerChip({ label: this.activeRate + '×', selected: this.panel === '速度' || this.locked,
          action: () => this.flip('速度') })
        if (this.hasEpisodes()) {
          PlayerIcon({ label: '选集', glyph: $r('sys.symbol.list_bullet'),
            selected: this.panel === '选集', action: () => this.flip('选集') })
        }
        if (this.cloud && !this.download && this.onOriginal) {
          PlayerIcon({ label: this.originalTasks.includes(this.currentIndex) ? '已加入下载' : '下载原件',
            glyph: this.originalTasks.includes(this.currentIndex) ? $r('sys.symbol.checkmark_circle') :
              $r('sys.symbol.arrow_down_circle'),
            available: !this.reservingOriginal && !this.originalTasks.includes(this.currentIndex),
            action: () => this.saveOriginal() })
        }
        PlayerIcon({ label: '音轨与字幕', glyph: $r('sys.symbol.speaker_wave_2'),
          selected: this.panel === '字幕', action: () => this.flip('字幕') })
        if (online(this.currentUrl) && !this.protectedMedia()) {
          PlayerIcon({ label: '投屏', glyph: $r('sys.symbol.waveform_tv'),
            selected: this.panel === '投屏', action: () => this.flip('投屏') })
        }
        PlayerIcon({ label: '设置', glyph: $r('sys.symbol.gearshape'),
          selected: this.panel === '设置', action: () => this.flip('设置') })
        if (!this.isAudio && this.ready) {
          if (!this.protectedMedia() && !online(this.currentUrl)) {
            PlayerIcon({ label: '截图', glyph: $r('sys.symbol.camera'), action: () => { this.captureFrame() } })
          }
          PlayerIcon({ label: this.pipActive ? '回到应用' : '画中画', glyph: $r('sys.symbol.rectangle_on_rectangle'),
            selected: this.pipActive, action: () => { this.pictureInPicture() } })
        }
      }
    }.scrollable(ScrollDirection.Horizontal).align(Alignment.Center).constraintSize({ maxWidth: this.sideWidth > 0 && this.shortPlayer ? '60%' : '100%' })
    .scrollBar(BarState.Off)
  }

  @Builder
  private playerHeader() {
    Row({ space: 10 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_left')).fontColor([Color.White]).fontSize(20)
      }.attributeModifier(pressLight).backgroundColor('#6638383C').width(40).height(40).accessibilityText('返回')
        .onClick(() => { if (!this.closePanel()) this.onClose() })
      Text(this.currentTitle).layoutWeight(1).fontSize(15).fontWeight(FontWeight.Medium)
        .fontColor(Color.White).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.shortPlayer && this.sideWidth > 0 && !this.panel) {
        this.toolsRow()
      }
      if (!this.protectedMedia()) {
        PlayerIcon({ label: '外部播放', glyph: $r('sys.symbol.share'), action: () => {
          if (this.protectedMedia() || !this.authorized()) return
          this.clearBoost()
          openOutside(this.context(), this.currentUrl, mimeOf(extension(this.currentTitle, this.currentUrl)))
            .then(() => { if (this.playing) this.toggle() })
            .catch(() => this.tip('没有可打开该地址的播放器'))
        } })
      }
    }.width('100%').padding({ left: 12, right: 12, top: this.shortPlayer ? 4 : 12, bottom: this.shortPlayer ? 4 : 12 })
  }

  @Builder
  private bar() {
    if (this.shortPlayer && this.sideWidth > 0 && !this.panel) {
      Row({ space: 20 }) {
        this.transport()
        Column() {
          this.timeline()
        }.layoutWeight(1)
      }.width('100%').padding({ left: 12, right: 12, top: 4, bottom: 4 })
    } else {
      Column({ space: this.shortPlayer ? 2 : 8 }) {
        this.timeline()
        this.transport()
        if (!this.shortPlayer || this.sideWidth === 0) {
          this.toolsRow()
        }
      }.width('100%').padding({ top: this.shortPlayer ? 0 : 8, left: 12, right: 12, bottom: this.shortPlayer ? 4 : 12 })
    }
  }

  @Builder
  private dock() {
    Column() {
      Row() {
        Text(this.panel === '字幕' ? '音轨与字幕' : this.panel)
          .fontSize(18).fontColor(Color.White).fontWeight(FontWeight.Medium).layoutWeight(1)
        PlayerIcon({ label: '关闭', glyph: $r('sys.symbol.xmark'), action: () => { this.closePanel() } })
      }.width('100%').padding({ left: 16, right: 8, top: 4 })
      Column() {
        if (this.panel === '选集') {
          this.episodes()
        } else {
          this.options()
        }
      }.layoutWeight(1).width('100%')
    }.width(this.sideWidth > 0 ? this.sideWidth : '100%')
    .height(this.sideWidth > 0 ? '100%' : '72%').backgroundColor('#1C1C1F')
  }

  @Builder
  private episodes() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Search({ value: this.episodeQuery, placeholder: '搜索选集' }).layoutWeight(1)
          .backgroundColor('#303033').fontColor(Color.White).placeholderColor('#AAAAB1').height(40)
          .onChange((value: string) => this.searchEpisodes(value))
        Text('连播').fontColor(Color.White).fontSize(14)
        Toggle({ type: ToggleType.Switch, isOn: this.autoNext })
          .accessibilityText('自动连播').onChange((value: boolean) => { this.autoNext = value })
      }.width('100%')
      Row({ space: 8 }) {
        ForEach(['默认', '正序', '倒序'], (name: string, order: number) => {
          PlayerChip({ label: name, selected: this.episodeOrder === order, action: () => this.reorder(order) })
        })
        Blank()
        Text(this.episodeRows.length + ' 集').fontColor('#AEAEBA').fontSize(13)
      }.width('100%')
      if (this.episodeRows.length > 0) {
        List({ scroller: this.episodeScroller }) {
          Repeat<number>(this.episodeRows).each((row: RepeatItem<number>) => {
            ListItem() {
              Button({ type: ButtonType.Normal }) {
                Row({ space: 8 }) {
                  if (row.item === this.currentIndex) {
                    SymbolGlyph($r('sys.symbol.play_fill')).fontSize(14).fontColor(['#97B9FF'])
                  }
                  Text(this.playlist[row.item].title).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    .fontColor(row.item === this.currentIndex ? '#97B9FF' : Color.White).fontSize(16).layoutWeight(1)
                  Text(this.episodeProgress(row.item)).fontColor('#BCBCC3').fontSize(13)
                }.width('100%')
              }.attributeModifier(pressLight).width('100%').height(48).borderRadius(12)
                .backgroundColor(row.item === this.currentIndex ? '#223862BB' : Color.Transparent)
                .padding({ left: 10, right: 10 }).onClick(() => this.chooseEpisode(row.item))
            }
          }).key((index: number) => index.toString()).virtualScroll()
        }.layoutWeight(1).width('100%')
          .onAppear(() => {
            this.listMounted = true
            this.focusEpisode()
          })
          .onDisAppear(() => { this.listMounted = false })
      } else {
        Text('没有匹配的选集').fontColor('#AEAEBA').fontSize(14).layoutWeight(1)
      }
    }.height(this.sideWidth || this.shortPlayer ? '100%' : '36%').padding({ left: 12, right: 12, top: 12 }).width('100%').backgroundColor('#1C1C1F')
  }

  @Builder
  private options() {
    Scroll() {
      Column({ space: 14 }) {
        if (this.panel === '投屏' && !this.protectedMedia()) {
          CastPanel({ source: this.currentUrl, selected: this.$casting, onPlaying: () => {
            this.clearBoost()
            if (this.playing) {
              this.toggle()
            }
          } })
        } else if (this.panel === '速度') {
          Text('播放速度').fontColor(Color.White).fontSize(16).fontWeight(FontWeight.Medium)
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(RATES, (rate: number) => {
              PlayerChip({ label: rate + '×', selected: this.speed === rate, action: () => {
                this.speed = rate
                this.clearBoost()
                this.updateRate()
                this.closePanel()
              } })
            })
          }
          Text('长按倍速').fontColor(Color.White).fontSize(16).fontWeight(FontWeight.Medium)
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(HOLD_RATES, (rate: number) => {
              PlayerChip({ label: rate + '×', selected: this.holdRate === rate, action: () => { this.holdRate = rate } })
            })
          }
          Text('长按时横滑调速，上滑锁定，下滑恢复。').fontColor('#BCBCC3').fontSize(14)
        } else if (this.panel === '设置') {
          if (!this.isAudio && deviceInfo.deviceType === 'phone') {
            Row() {
              Text('随视频方向旋转').layoutWeight(1).fontColor(Color.White)
              Toggle({ type: ToggleType.Switch, isOn: this.autoRotate }).accessibilityText('随视频方向旋转')
                .onChange((value: boolean) => {
                  this.autoRotate = value
                  this.videoSize(this.videoWidth, this.videoHeight)
                })
            }.width('100%')
          }
          if (!this.protectedMedia() || this.activeMark) {
            Row() {
              Text('记住播放进度').layoutWeight(1).fontColor(Color.White)
              Toggle({ type: ToggleType.Switch, isOn: this.resumeEnabled }).accessibilityText('记住播放进度')
                .onChange((value: boolean) => { this.resumeEnabled = value })
            }.width('100%')
          }
          ForEach(['片头', '片尾'], (label: string, i: number) => {
            Row() {
              Text('跳过' + label).layoutWeight(1).fontColor(Color.White)
              PlayerIcon({ label: '减少' + label + '时间', glyph: $r('sys.symbol.minus'), action: () => {
                if (i === 0) this.intro = Math.max(0, this.intro - 5)
                else this.outro = Math.max(0, this.outro - 5)
              } })
              Text((i === 0 ? this.intro : this.outro).toString() + ' 秒')
                .fontColor(Color.White).textAlign(TextAlign.Center).width(68)
              PlayerIcon({ label: '增加' + label + '时间', glyph: $r('sys.symbol.plus'), action: () => {
                if (i === 0) this.intro = Math.min(600, this.intro + 5)
                else this.outro = Math.min(600, this.outro + 5)
              } })
            }.width('100%')
          })
          Text('定时暂停').fontColor(Color.White)
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach([0, 15, 30, 60], (v: number) => {
              PlayerChip({ label: v === 0 ? '关闭' : v + ' 分', selected: this.nap === v, action: () => this.schedule(v) })
            })
          }
          Text('双击暂停或继续，横滑调整进度，双指缩放画面。')
            .fontSize(14).fontColor('#BCBCC3').width('100%')
        } else if (this.panel === '字幕') {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(this.audioTracks, (t: Track) => {
              PlayerChip({ label: t.name, selected: this.selectedAudio === t.index,
                action: () => { this.selectTrack(t.index, false) } })
            })
            ForEach(this.subTracks, (t: Track) => {
              PlayerChip({ label: t.name, selected: this.integratedSubtitles && this.selectedSubtitle === t.index,
                action: () => { this.selectTrack(t.index, true) } })
            })
            PlayerChip({ label: '本地字幕', selected: this.localSubtitle, action: () => { this.chooseSubtitle() } })
            PlayerChip({ label: '关闭字幕', selected: !this.localSubtitle && this.sidecar < 0 &&
              (!this.integratedSubtitles || this.selectedSubtitle < 0),
              action: () => {
                this.cancelCaptions()
                this.useCaptions([], -1)
              } })
          }
          if (this.localSubtitle || this.sidecar >= 0) {
            Row({ space: 8 }) {
              Text('时间校正').fontSize(15).fontColor(Color.White)
              Slider({ min: -10000, max: 10000, value: this.subtitleDelay, step: 100 }).layoutWeight(1)
                .selectedColor('#82A8FF').trackColor('#434348').blockColor(Color.White)
                .accessibilityText('字幕时间校正 ' + this.delayLabel())
                .onChange((ms: number) => this.changeSubtitleDelay(ms))
              Text(this.delayLabel()).fontSize(14).fontColor('#BCBCC3').width(68).textAlign(TextAlign.End)
            }.width('100%').constraintSize({ minHeight: 44 })
          }
          Row({ space: 8 }) {
            Text('距底部').fontSize(15).fontColor(Color.White)
            Slider({ min: 0, max: 40, value: this.subtitleBottom, step: 1 }).layoutWeight(1)
              .selectedColor('#82A8FF').trackColor('#434348').blockColor(Color.White)
              .accessibilityText('字幕距底部 ' + this.subtitleBottom + '%')
              .onChange((percent: number) => { this.subtitleBottom = Math.round(percent) })
            Text(this.subtitleBottom + '%').fontSize(14).fontColor('#BCBCC3').width(44).textAlign(TextAlign.End)
          }.width('100%').constraintSize({ minHeight: 44 })
          Row({ space: 8 }) {
            Text('字号').fontSize(15).fontColor(Color.White)
            Slider({ min: 12, max: 36, value: this.subtitleSize, step: 1 }).layoutWeight(1)
              .selectedColor('#82A8FF').trackColor('#434348').blockColor(Color.White)
              .accessibilityText('字幕字号 ' + this.subtitleSize)
              .onChange((n: number) => { this.subtitleSize = Math.round(n) })
            Text(this.subtitleSize.toString()).fontSize(14).fontColor('#BCBCC3').width(44).textAlign(TextAlign.End)
          }.width('100%').constraintSize({ minHeight: 44 })
          if (this.autoAvailable) {
            Row() {
              Text('自动匹配同目录字幕').layoutWeight(1).fontSize(15).fontColor(Color.White)
              Toggle({ type: ToggleType.Switch, isOn: this.autoCaptions }).accessibilityText('自动匹配同目录字幕')
                .onChange((value: boolean) => {
                  this.autoCaptions = value
                  if (!value && this.automaticRead) this.cancelCaptions()
                  if (value) {
                    this.pendingAuto = true
                    this.startAutoCaptions()
                  }
                })
            }.width('100%').constraintSize({ minHeight: 44 })
          }
          if (this.sidecarNames.length > 0) {
            Row({ space: 4 }) {
              Text('同目录字幕').layoutWeight(1).fontSize(14).fontColor('#BCBCC3')
              if (this.captionPages > 1) {
                PlayerIcon({ label: '上一页字幕', glyph: $r('sys.symbol.chevron_left'), available: this.captionPage > 0,
                  action: () => this.showCaptionPage(this.captionPage - 1) })
                Text((this.captionPage + 1) + ' / ' + this.captionPages).fontSize(14).fontColor('#BCBCC3')
                PlayerIcon({ label: '下一页字幕', glyph: $r('sys.symbol.chevron_right'),
                  available: this.captionPage + 1 < this.captionPages, action: () => this.showCaptionPage(this.captionPage + 1) })
              }
            }.width('100%')
            ForEach(this.sidecarNames, (name: string, index: number) => {
              Button({ type: ButtonType.Normal }) {
                Row({ space: 10 }) {
                  if (this.loadingCaption === this.captionIndex(index)) {
                    LoadingProgress().width(20).height(20).color('#97B9FF')
                  } else {
                    SymbolGlyph(this.sidecar === this.captionIndex(index) ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.doc_text'))
                      .fontSize(20).fontColor([this.sidecar === this.captionIndex(index) ? '#97B9FF' : Color.White])
                  }
                  Text(name).fontSize(15).fontColor(Color.White).layoutWeight(1).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
                  if (this.loadingCaption === this.captionIndex(index)) {
                    SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor(['#BCBCC3'])
                  }
                }.width('100%')
              }.attributeModifier(pressLight).height(48).width('100%').borderRadius(12)
                .padding({ left: 12, right: 12 })
                .backgroundColor(this.sidecar === this.captionIndex(index) ? '#385B8B' : '#303033')
                .accessibilityText((this.loadingCaption === this.captionIndex(index) ? '取消载入 ' :
                  this.sidecar === this.captionIndex(index) ? '已选中 ' : '') + name)
                .onClick(() => this.chooseSidecar(this.captionIndex(index)))
            }, (name: string, index: number) => this.captionIndex(index) + ':' + name)
          }
        }
      }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
    }.constraintSize({ maxHeight: this.sideWidth || this.shortPlayer ? '100%' : '32%' }).width('100%').backgroundColor('#1C1C1F')
  }

  @Builder
  private playbackOverlay() {
    if (this.scrubbing) {
      Column({ space: 4 }) {
        Text(clock(this.playhead) + ' / ' + clock(this.duration)).fontSize(20).fontColor(Color.White)
        Text((this.playhead >= this.startTime ? '+' : '−') + clock(Math.abs(this.playhead - this.startTime)))
          .fontSize(14).fontColor('#97B9FF')
      }.padding(16).backgroundColor('#CC1C1C1F').borderRadius(20).hitTestBehavior(HitTestMode.None)
    } else if (this.hint.length > 0) {
      Column({ space: 8 }) {
        if (this.boostSteps.length > 0) {
          Row({ space: 8 }) {
            ForEach(this.boostSteps, (rate: number) => {
              Text(rate + '×').fontSize(15).fontWeight(FontWeight.Medium)
                .fontColor(rate === this.activeRate ? '#97B9FF' : '#CECED4')
            })
          }
        }
        Text(this.hint).fontColor(Color.White).fontSize(14)
      }.padding(16).backgroundColor('#CC1C1C1F').borderRadius(20).hitTestBehavior(HitTestMode.None)
    }
    if (this.locked && !this.scrubbing) {
      Column() {
        Button() {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.lock_fill')).fontSize(14).fontColor([Color.White])
            Text(this.activeRate + '×').fontSize(14).fontColor(Color.White)
          }
        }.attributeModifier(pressLight).height(40).backgroundColor('#AD303033').padding({ left: 14, right: 14 })
          .accessibilityText('取消倍速锁定').onClick(() => { this.clearBoost() })
      }.alignItems(HorizontalAlign.End).width('100%').height('100%').padding(12)
        .hitTestBehavior(HitTestMode.Transparent)
    }
  }

  @Builder
  private screen() {
    Stack() {
      XComponent({ type: XComponentType.SURFACE, id: 'wenxi-screen', controller: this.surface })
        .height('100%').width('100%').scale({ x: this.zoom, y: this.zoom })
        .onLoad(() => { this.load(this.currentUrl, this.currentTitle) })
      if (this.isAudio && this.ready) {
        Text(this.currentTitle).fontSize(24).fontWeight(FontWeight.Bold).textAlign(TextAlign.Center)
          .fontColor('#DAE6FF').maxLines(3).padding(20)
      }
      if (this.caption.length > 0) {
        Column() {
          Text(this.caption).fontColor(Color.White).fontSize(this.subtitleSize).padding(5)
            .backgroundColor('#99000000').textAlign(TextAlign.Center)
            .margin({ bottom: Math.round(this.screenHeight * this.subtitleBottom / 100) })
        }.width('100%').height('100%').justifyContent(FlexAlign.End)
      }
      if (this.error.length > 0) {
        Column({ space: 16 }) {
          Text(this.error).fontColor(Color.White).fontSize(16).textAlign(TextAlign.Center)
          if (this.retryAllowed) {
            PlayerChip({ label: '重试', selected: true, action: () => { this.load(this.currentUrl, this.currentTitle, true) } })
          } else {
            PlayerChip({ label: '返回传输', selected: true, action: () => this.onClose() })
          }
        }.padding(15)
      } else if (!this.ready) {
        LoadingProgress().color('#97B9FF').width(44).height(44)
      }
      if (this.ready) {
        this.playbackOverlay()
      }
    }.layoutWeight(1).width('100%').backgroundColor(Color.Black).clip(true)
    .onAreaChange((_old: Area, area: Area) => {
      const height = Number(area.height)
      if (height > 0) this.screenHeight = height
    })
    .onTouch((event: TouchEvent) => this.screenTouch(event))
    .gesture(GestureGroup(GestureMode.Exclusive,
      PinchGesture().onActionStart(() => { this.startZoom = this.zoom })
        .onActionUpdate((event: GestureEvent) => {
          this.zoom = Math.max(1, Math.min(4, event.scale * this.startZoom))
        }),
      PanGesture({ direction: PanDirection.Horizontal }).onActionStart(() => {
        if (this.holding || !this.fingerDown || !this.ready || this.duration <= 0) return
        this.startTime = this.playhead
        this.scrubbing = true
      }).onActionUpdate((event: GestureEvent) => {
        if (!this.scrubbing || this.holding) return
        this.playhead = Math.max(0, Math.min(this.duration, this.startTime + event.offsetX * 300))
      }).onActionEnd(() => {
        if (!this.scrubbing) return
        this.scrubbing = false
        this.seek(this.playhead)
      }).onActionCancel(() => { this.cancelScrub() }),
      LongPressGesture({ duration: 500 }).onAction(() => { this.beginHold() })
        .onActionEnd(() => this.endHold(false)).onActionCancel(() => this.endHold(true)),
      TapGesture({ count: 2 }).onAction(() => { this.toggle() }),
      TapGesture().onAction(() => {
        if (!this.closePanel()) this.setControls(!this.showControls)
      })
    ))
  }

  build() {
    if (this.preview && !this.download) {
      DocumentPreview({ title: this.title, url: this.url, headers: this.headers, bytes: this.bytes, cloud: this.cloud,
        valid: this.checkAccount, refresh: this.refresh, onClose: this.onClose, onCopyText: this.onCopyText,
        canDownload: this.cloud && !!this.onOriginal, saving: this.reservingOriginal, document: this.document,
        added: this.originalTasks.includes(-1), onOriginal: (document: DocumentReceipt) => this.saveOriginal(document) })
    } else {
      Row() {
        Column() {
          if (this.showControls || this.error.length > 0) {
            this.playerHeader()
          }
          this.screen()
          if (this.showControls || this.error.length > 0) {
            if (!this.sideWidth && this.panel && this.shortPlayer) {
              this.dock()
            } else {
              if (!this.sideWidth && this.panel === '选集') {
                this.episodes()
              } else if (!this.sideWidth && this.panel) {
                this.options()
              }
              this.bar()
            }
          }
        }.layoutWeight(1).height('100%')
        if (this.sideWidth > 0 && this.panel && (this.showControls || this.error.length > 0)) {
          this.dock()
        }
      }.width('100%').height('100%').backgroundColor('#101011')
      .onAreaChange((_old: Area, area: Area) => this.resizePlayer(area))
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) clearTimeout(this.controlsTimer)
        if (event.type === TouchType.Up || event.type === TouchType.Cancel) this.autoHideControls()
      })
    }
  }
}
