import { touchFeedback } from '../core/Feedback'
import { accessibility } from '@kit.AccessibilityKit'
import { WindowAppearance } from '../core/WindowAppearance'
import { Sections } from '../core/Controls'
import { sheetMaterial } from '../core/SystemMaterial'
import { FrameChoice, PlaybackRates, OptionTitle, OptionRow, PlayerSwitch, PlayerAdjust, SkipTime, ToolButton, EpisodeList } from './PlayerOptions'
import { MediaNotice, MediaAction, PlayerIcon, PlayerLabel } from './PlayerControls'
import { AudioStage } from './AudioStage'
import { VideoControls } from './purapily/components/VideoControls'
import { HeaderGlassControl } from './purapily/components/HeaderGlassControl'
import { PlayerLevelBar } from './purapily/components/PlayerLevelBar'
import type { PlaybackPlayer } from './purapily/services/PlaybackPlayer'
import { PlaybackSleepTimer } from './purapily/services/PlaybackSleepTimer'
import { PlaybackObservation, PlaybackObservationSample } from './purapily/services/PlaybackObservation'
import { PlaybackSeekQueue, seekPlaybackTrack } from './purapily/services/PlaybackSeek'
import { PlayerSurface, PlayerSurfaceHost } from './purapily/services/PlayerSurfaceNode'
import { playbackDragAxis, playbackSeekSpan } from './purapily/utils/PlaybackGesture'
import { VideoFrame, fitVideo } from './purapily/utils/PlaybackViewport'
import { BoostControl, RateQueue, FIXED_RATES, PLAYER_RATES, boostDefaults, orderedEpisodes,
  preferredRate, resumeAt } from './PlaybackModel'
import { pressLight, fixedLight, supportsPressLight } from '../core/TouchLight'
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
import { PiPWindow, window } from '@kit.ArkUI'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { CloudMark, DocumentReceipt, DownloadPlayback, SaveOriginal, FolderPlaylist, FolderSource, MediaItem, MediaRefresh, MediaSourceTicket, Caption, clock, extension, mimeOf, parseCaptions,
  captionAt } from './MediaFormat'
import { DocumentPreview, online, openOutside, readBytes, decodeBytes } from './Preview'

export { MediaItem }

interface Track {
  name: string
  index: number
}

class TrackChoice {
  revision: number = 0
  next: number = -1
  running: boolean = false

  request(index: number = -1): void {
    this.revision++
    this.next = index
  }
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
  @Prop safeTop: number = 0
  @Prop safeBottom: number = 0
  @Prop safeLeft: number = 0
  @Prop safeRight: number = 0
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
  @State private videoWidth: number = 0
  @State private videoHeight: number = 0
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
  private overdueSeek: number = -1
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
  @State private findingEpisode: boolean = false
  @State private episodeRows: number[] = []
  @State private autoNext: boolean = false
  @State private resumeEnabled: boolean = true
  @State private selectedAudio: number = -1
  @State private selectedSubtitle: number = -1
  @State private localSubtitle: boolean = false
  @State private integratedSubtitles: boolean = true
  @State private ordered: number[] = []
  private boost: BoostControl = new BoostControl()
  private rates: RateQueue = new RateQueue()
  private rateTimer: number = -1
  private hintTimer: number = -1
  private fingerDown: boolean = false
  private holding: boolean = false
  private fingerX: number = 0
  private fingerY: number = 0
  private originX: number = 0
  private drag: string = ''
  private levelStart: number = 0
  private levelTimer: number = -1
  private volume: number = 1
  @State private levelKind: string = ''
  @State private levelValue: number = 0
  @State private adjustingLevel: boolean = false
  private audioChoice: TrackChoice = new TrackChoice()
  private subtitleChoice: TrackChoice = new TrackChoice()
  @State private intro: number = 0
  @State private outro: number = 0
  @State private nap: number = 0
  @State private panel: string = ''
  @State private fromSettings: boolean = false
  @State private caption: string = ''
  @State private subtitleSize: number = 17
  @State private subtitleDelay: number = 0
  @State private subtitleBottom: number = 4
  @State private screenHeight: number = 0
  @State private screenWidth: number = 0
  @State private frame: VideoFrame = { width: 0, height: 0 }
  @State private barHeight: number = 0
  @State private bufferedUntil: number = 0
  @State private inlineSurface: boolean = false
  private surfaceHost?: PlayerSurfaceHost
  private surfaceStarted: boolean = false
  @State private audioTracks: Track[] = []
  @State private subTracks: Track[] = []
  @State private screenLocked: boolean = false
  @State private fillScreen: boolean = false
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
  private sleepTimer?: PlaybackSleepTimer
  private seekQueue?: PlaybackSeekQueue
  private seeking: number = -1
  private seekTimer: number = -1
  private observation?: PlaybackObservation
  @State private playbackDelayed: boolean = false
  private startZoom: number = 1
  private startTime: number = 0
  private foreground: boolean = true
  private resumeOnShow: boolean = false
  private pipStarting: boolean = false
  private pipOperation: boolean = false
  private lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      this.foreground = false
      this.pauseHidden()
    },
    onApplicationForeground: () => {
      this.foreground = true
      this.sleepTimer?.check()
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
    this.resetSeek(true)
    this.clearBoost()
    this.finishSurface(true)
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
    this.onBackReady(() => this.backFromPlayer())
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
    this.sleepTimer?.cancel()
    this.detachPip()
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
    if ((!this.playing && !this.screenLocked) || !this.ready || this.isAudio || this.panel || !this.showControls || this.hidden() ||
      this.gone || this.error || this.pipActive || this.pipStarting) return
    this.controlsTimer = setTimeout(() => {
      if ((!this.playing && !this.screenLocked) || !this.ready || this.panel || this.error || this.gone || this.hidden() ||
        this.fingerDown || this.holding || this.scrubbing || this.pipActive || this.pipStarting) return
      try {
        if (canIUse('SystemCapability.BarrierFree.Accessibility.Vision') && accessibility.isScreenReaderOpenSync()) return
      } catch {}
      this.setControls(false)
    }, 3000)
  }

  private setControls(visible: boolean): void {
    this.showControls = visible
    this.appearance?.controls(this.displayId, visible && !this.screenLocked)
    this.autoHideControls()
  }

  private host(): PlayerSurfaceHost {
    if (!this.surfaceHost) this.surfaceHost = new PlayerSurfaceHost(new PlayerSurface(this.surface))
    return this.surfaceHost
  }

  private async startSurface(): Promise<void> {
    if (this.surfaceStarted || this.gone) return
    this.surfaceStarted = true
    const host = this.host()
    const id = await host.waitSurface((): boolean => !this.gone && host === this.surfaceHost)
    if (this.gone || host !== this.surfaceHost) return
    if (!id || id === '0') {
      // PuraPily's inline player can also host the SDK surface directly.
      this.surfaceHost = undefined
      this.surface = new XComponentController()
      this.inlineSurface = true
      return
    }
    await this.load(this.currentUrl, this.currentTitle)
  }

  private fitSurface(): void {
    if (!this.screenWidth || !this.screenHeight || !this.videoWidth || !this.videoHeight) return
    const next = fitVideo(this.screenWidth, this.screenHeight, this.videoWidth, this.videoHeight, this.fillScreen)
    if (next.width !== this.frame.width || next.height !== this.frame.height) this.frame = next
  }

  private configureVideo(player: PlaybackPlayer): void {
    if (deviceInfo.sdkApiVersion >= 20) {
      try {
        const aspect = media.VideoScaleType.VIDEO_SCALE_TYPE_SCALED_ASPECT
        if (player.videoScaleType !== aspect) player.videoScaleType = aspect
      } catch {}
    }
    try { this.videoSize(player.width, player.height) } catch {}
  }

  private videoSize(width: number, height: number): void {
    if (width >= 1 && height >= 1 && Number.isFinite(width) && Number.isFinite(height)) {
      const changed = this.videoWidth !== width || this.videoHeight !== height
      this.videoWidth = width
      this.videoHeight = height
      this.fitSurface()
      if (changed) this.syncPipSize()
    }
    this.appearance?.video(this.displayId, this.autoRotate && !this.isAudio, this.videoWidth, this.videoHeight)
  }

  private keepOn(enabled: boolean): void {
    if (!enabled && this.error && !this.gone) {
      this.screenLocked = false
      this.endObservation()
      this.resetSeek()
      this.setControls(true)
    }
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

  private toggleEpisodeSearch(): void {
    this.findingEpisode = !this.findingEpisode
    if (!this.findingEpisode) this.searchEpisodes('')
  }

  private searchEpisodes(value: string): void {
    this.episodeQuery = value
    const key = value.trim().toLowerCase()
    this.episodeRows = key.length ? this.ordered.filter((i: number) =>
      this.playlist[i].title.toLowerCase().includes(key)) : this.ordered.slice()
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
    this.endObservation()
    this.resetSeek()
    this.cancelRequests()
    this.finishSurface(true)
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

  private endObservation(): void {
    this.observation?.cancelFirstFrame()
    this.observation?.stopSampling()
    this.observation = undefined
    this.playbackDelayed = false
  }

  private observePlayback(serial: number): void {
    if (!this.surfaceStarted || this.gone) return
    const observation = new PlaybackObservation()
    this.observation = observation
    const current = (): boolean => this.observation === observation && serial === this.generation &&
      !this.gone && !this.error
    const delayed = (): void => {
      if (current() && !this.hidden() && (!this.ready || this.playing)) this.playbackDelayed = true
    }
    observation.start(this.playhead, delayed, (): PlaybackObservationSample | null => {
      if (!current()) return null
      return { position: this.playhead, bufferedEnd: this.bufferedUntil,
        checkStall: this.playing && !this.hidden() && !this.scrubbing && this.seeking < 0 }
    }, delayed)
  }

  private async load(path: string, name: string, retry: boolean = false): Promise<void> {
    if (retry && ((!this.error && !this.playbackDelayed && this.ticketState !== 'deferred') || !this.retryAllowed)) return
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
    this.frame = { width: 0, height: 0 }
    this.bufferedUntil = 0
    if (this.isAudio) {
      this.detachPip()
      this.videoSize(0, 0)
    }
    this.playhead = 0
    this.duration = 0
    this.zoom = 1
    this.screenLocked = false
    this.fillScreen = false
    this.savedAt = 0
    this.error = ''
    this.retryAllowed = true
    this.panel = ''
    this.fromSettings = false
    this.caption = ''
    this.setControls(true)
    this.captions = []
    this.audioTracks = []
    this.subTracks = []
    this.audioChoice = new TrackChoice()
    this.subtitleChoice = new TrackChoice()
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
    this.observePlayback(serial)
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
      const current = (): boolean => !this.gone && serial === this.generation && this.player === p
      if (deviceInfo.sdkApiVersion >= 20) {
        p.on('playbackRateDone', (rate: number) => { if (current()) this.acknowledgeRate(serial, rate) })
      } else {
        p.on('speedDone', (speed: number) => {
          const index = SPEEDS.indexOf(speed as media.PlaybackSpeed)
          if (current() && index >= 0) this.acknowledgeRate(serial, FIXED_RATES[index])
        })
      }
      p.on('error', (e: BusinessError) => {
        if (current()) {
          if (!this.error) this.error = this.protectedMedia() ? '播放失败，请重新打开文件或检查媒体格式' :
            '无法播放，请检查链接和格式（' + e.code.toString() + '）'
          this.stream?.close()
          this.playing = false
          this.ready = false
          this.keepOn(false)
        }
      })
      p.on('stateChange', (state: media.AVPlayerState) => {
        if (current() && !this.error) {
          this.onState(p, state, serial).catch(() => {
            if (current()) {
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
        if (current() && !this.error && !this.isAudio) this.videoSize(width, height)
      })
      p.on('durationUpdate', (ms: number) => {
        if (!current() || this.error || !(ms > 0) || !Number.isFinite(ms)) return
        const late = this.ready && !this.duration
        this.duration = ms
        if (late && this.playhead < 2000 && !this.scrubbing && this.seeking < 0 && this.authorized()) {
          this.restorePosition()
        }
      })
      p.on('startRenderFrame', () => {
        if (!current()) return
        this.observation?.cancelFirstFrame()
        this.playbackDelayed = false
      })
      p.on('bufferingUpdate', (kind: media.BufferingInfoType, value: number) => {
        if (!current() || this.error) return
        if (kind === media.BufferingInfoType.BUFFERING_START) this.observation?.setBuffering(true)
        if (kind === media.BufferingInfoType.BUFFERING_END) this.observation?.setBuffering(false)
        if (this.scrubbing || !this.ready || kind !== media.BufferingInfoType.CACHED_DURATION ||
          !Number.isFinite(value) || value < 0) return
        this.bufferedUntil = Math.min(this.duration, this.playhead + value)
      })
      p.on('timeUpdate', (ms: number) => {
        if (!current() || !Number.isFinite(ms) || ms < 0 || this.scrubbing || this.seeking >= 0 ||
          !this.ready || !this.authorized()) {
          return
        }
        if (ms > this.playhead) {
          this.observation?.cancelFirstFrame()
          this.playbackDelayed = false
        }
        this.observePosition(ms)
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
        if (current()) this.seekDone(ms)
      })
      p.on('subtitleUpdate', (item: media.SubtitleInfo) => {
        if (current() && this.integratedSubtitles) {
          this.caption = item.text ?? ''
        }
      })
      if (download || this.protectedMedia()) {
        const stream = new CloudPlayback(ticket.url, ticket.headers, ticket.bytes, extension(name, path),
          (reason: string, retryable: boolean = true) => {
            if (current()) {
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
        this.endObservation()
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

  private restorePosition(): void {
    if (!(this.duration > 0)) return
    const saved = !this.resumeEnabled ? 0 : this.protectedMedia() ?
      this.activeMark?.read(this.duration) ?? 0 : resumeAt(Number(this.prefs?.getSync(this.progressKey(), 0) ?? 0), this.duration)
    const start = Math.max(this.intro * 1000, saved)
    if (((this.activeMark && saved > 0) || this.hidden()) && !this.retryAt && start > 0 && start < this.duration - 2000) {
      // restoreRetry also handles a player prepared while backgrounded.
      this.retryAt = start
    }
    if (this.activeMark && this.retryAt > 0 && this.retryAt < this.duration) this.restoringMark = this.retryAt
    if (this.retryAt) this.restoreRetry()
    else if (start > 0 && start < this.duration - 2000) {
      if (this.seek(start) && saved === start) this.showHint('已续播至 ' + clock(saved))
    }
  }

  private async onState(p: media.AVPlayer, state: media.AVPlayerState, serial: number): Promise<void> {
    if (state === 'initialized') {
      if (!this.isAudio) {
        p.surfaceId = this.surface.getXComponentSurfaceId()
      }
      await p.prepare()
    } else if (state === 'prepared') {
      if (Number.isFinite(p.duration) && p.duration > 0) this.duration = p.duration
      this.ready = true
      if (!this.authorized()) return
      if (!this.isAudio) this.configureVideo(p)
      if (this.volume !== 1) {
        try { p.setVolume(this.volume) } catch {}
      }
      this.restorePosition()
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
      if (!this.playing || this.isAudio) {
        this.observation?.cancelFirstFrame()
        this.playbackDelayed = false
      }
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
      const audio = this.audioChoice.revision
      const subtitles = this.subtitleChoice.revision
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
      if (serial !== this.generation || this.player !== p) return
      if (audio === this.audioChoice.revision) {
        this.selectedAudio = this.audioTracks.find((track: Track) => selected.includes(track.index))?.index ?? -1
      }
      if (subtitles !== this.subtitleChoice.revision) return
      this.selectedSubtitle = this.subTracks.find((track: Track) => selected.includes(track.index))?.index ?? -1
      this.pendingAuto = true
      this.startAutoCaptions()
    } catch (_) {}
  }

  private async selectTrack(index: number, subtitle: boolean): Promise<void> {
    const player = this.player
    if (!player || !this.ready || index < 0 || !this.authorized()) return
    if (subtitle) {
      this.pendingAuto = false
      this.cancelCaptions()
    }
    // Each native track type has one in-flight command. While it runs, keep
    // only the last tap, even if the user picked the original track again.
    const queue = subtitle ? this.subtitleChoice : this.audioChoice
    queue.request(index)
    if (queue.running) return
    queue.running = true
    const serial = this.generation
    const current = (): boolean => serial === this.generation && player === this.player && this.ready && this.authorized()
    try {
      while (queue.next >= 0 && current()) {
        const choice = queue.next
        const revision = queue.revision
        queue.next = -1
        try {
          if (choice !== (subtitle ? this.selectedSubtitle : this.selectedAudio)) await player.selectTrack(choice)
        } catch {
          if (current() && revision === queue.revision) this.tip(subtitle ? '字幕切换失败' : '音轨切换失败')
          continue
        }
        if (!current()) return
        if (!subtitle) {
          this.selectedAudio = choice
          continue
        }
        // Keep the decoder's actual index even after a local file or "off"
        // supersedes an embedded subtitle. Neither action re-enables it.
        this.selectedSubtitle = choice
        if (queue.revision !== revision) continue
        this.integratedSubtitles = true
        this.localSubtitle = false
        this.sidecar = -1
        this.captions = []
        this.caption = ''
      }
    } finally {
      queue.running = false
    }
  }

  private finish(): void {
    this.cancelScrub()
    this.clearBoost()
    this.screenLocked = false
    this.resetSeek()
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

  // A slow network seek can outlive our queue timeout or a trip to the
  // background. Until the decoder confirms progress, zero is not a new mark.
  private observePosition(ms: number): void {
    if (this.restoringMark <= 0 || this.retryAt || ms <= 0) return
    const expected = this.overdueSeek >= 0 ? this.overdueSeek : this.restoringMark
    if (ms >= expected) {
      this.restoringMark = 0
      this.overdueSeek = -1
    }
  }

  private seekDone(ms: number): void {
    if (this.error || !this.ready || !Number.isFinite(ms) || ms < 0 || !this.authorized()) return
    const target = this.seeking
    const delayed = this.overdueSeek >= 0 && Math.abs(this.overdueSeek - ms) <= 250
    if (target < 0) {
      if (!delayed || !this.restoringMark || this.retryAt) return
    } else if (delayed && Math.abs(target - ms) > Math.abs(this.overdueSeek - ms)) {
      this.overdueSeek = -1
      return
    } else if (this.completeSeek()) return
    if (this.player?.state === 'paused') this.stream?.suspend()
    if (this.scrubbing || (ms === 0 && this.restoringMark && target !== 0 && this.overdueSeek !== 0)) return
    this.overdueSeek = -1
    if (this.restoringMark > 0 && ms === this.restoringMark) this.showHint('已续播至 ' + clock(ms))
    this.restoringMark = 0
    this.playhead = ms
    if (this.captions.length) this.caption = captionAt(this.captions, ms - this.subtitleDelay)
    this.syncSession()
    this.persist(ms)
  }

  private resetSeek(background: boolean = false): void {
    if (!background) this.overdueSeek = -1
    else if (this.seeking >= 0) this.overdueSeek = this.seeking
    clearTimeout(this.seekTimer)
    this.seeking = -1
    this.seekQueue?.take()
  }

  // Keep the newest requested position visible while the decoder finishes its
  // previous seek. Never dispatch a queued seek to the next episode.
  private completeSeek(): boolean {
    if (this.seeking < 0) return false
    clearTimeout(this.seekTimer)
    const previous = this.seeking
    this.seeking = -1
    const next = this.seekQueue?.take()
    return !!next && next.target !== previous && this.seek(next.target)
  }

  private seek(ms: number): boolean {
    const player = this.player
    if (!player || this.duration <= 0 || !this.ready || this.hidden() || !this.authorized() ||
      !Number.isFinite(ms)) return false
    const target = Math.max(0, Math.min(this.duration, Math.floor(ms)))
    if (this.seeking >= 0) {
      if (!this.seekQueue) this.seekQueue = new PlaybackSeekQueue()
      this.seekQueue.replace(target, true, false)
      this.playhead = target
      this.bufferedUntil = 0
      return true
    }
    this.stream?.resume()
    const previous = this.playhead
    const serial = this.generation
    this.playhead = target
    this.seeking = target
    this.bufferedUntil = 0
    this.seekTimer = setTimeout(() => {
      if (serial !== this.generation || this.seeking !== target) return
      this.overdueSeek = target
      if (!this.completeSeek() && player.state === 'paused') this.stream?.suspend()
    }, 1500)
    try { seekPlaybackTrack(player, target, true) } catch (_) {
      this.resetSeek()
      this.playhead = previous
      if (player.state === 'paused') this.stream?.suspend()
      this.tip('当前媒体不支持跳转')
      return false
    }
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
    const boosted = this.boost.rate > 0
    this.rates.reset(actual)
    if (!boosted) this.speed = actual
    this.boost.reset()
    this.locked = false
    this.hideHint()
    this.activeRate = actual
    if (boosted && actual !== this.speed) {
      this.updateRate()
      // A synchronous rejection of the base rate has already reported it.
      if (this.speed === actual) return
    } else this.syncSession()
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
    if (this.screenLocked || !this.fingerDown || this.drag || this.panel || !this.playing || !this.ready || this.hidden() || this.scrubbing ||
      this.pipActive || this.error.length || !this.authorized()) return
    this.holding = true
    this.boost.begin(this.fingerX, this.fingerY, this.holdRate, PRECISE)
    this.updateRate()
    if (!this.boost.active) return
    this.showHint(this.locked ? '已锁定，下滑取消' : '横滑调速，上滑锁定')
    touchFeedback()
  }

  private endHold(cancelled: boolean): void {
    this.holding = false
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
      this.finishSurface(true)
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
      this.originX = event.touches[0].x ?? event.touches[0].windowX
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
    this.subtitleChoice.request()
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
    if (!automatic) this.subtitleChoice.request()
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
    this.subtitleChoice.request()
    const change = this.subtitleChoice.revision
    const current = (): boolean => serial === this.generation && change === this.subtitleChoice.revision && this.authorized()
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

  private syncPipSize(): void {
    if (!this.pip || this.videoWidth < 1 || this.videoHeight < 1) return
    try { this.pip.updateContentSize(Math.round(this.videoWidth), Math.round(this.videoHeight)) } catch {}
  }

  private detachPip(): void {
    const instance = this.pip
    const active = this.pipActive
    this.pip = undefined
    this.pipActive = false
    this.pipStarting = false
    if (!instance) return
    try { instance.off('stateChange') } catch {}
    try { instance.off('controlPanelActionEvent') } catch {}
    // An unresolved start owns its own stop, even if navigation removed all listeners.
    if (active && !this.pipOperation) {
      try { instance.stopPiP().catch(() => {}) } catch {}
    }
  }

  private attachPip(instance: PiPWindow.PiPController): void {
    this.pip = instance
    instance.on('stateChange', (state: PiPWindow.PiPState) => {
      if (this.gone || this.pip !== instance) return
      this.pipStarting = state === PiPWindow.PiPState.ABOUT_TO_START
      this.pipActive = state === PiPWindow.PiPState.STARTED
      if (state === PiPWindow.PiPState.STOPPED || state === PiPWindow.PiPState.ERROR) {
        this.pauseHidden()
        this.autoHideControls()
      }
    })
    instance.on('controlPanelActionEvent', (action: PiPWindow.PiPActionEventType) => {
      if (this.gone || this.pip !== instance || !this.ready || !this.authorized()) return
      if (action === 'playbackStateChanged') this.toggle()
      else if (action === 'fastForward' || action === 'fastBackward') {
        this.seek(this.playhead + (action === 'fastForward' ? 15000 : -15000))
      }
    })
  }

  private async pictureInPicture(): Promise<void> {
    const serial = this.generation
    const current = (): boolean => serial === this.generation && this.ready && !this.error &&
      !this.gone && !this.isAudio && this.authorized()
    if (this.pipOperation || this.pipStarting || this.hidden() || !current()) return
    this.pipOperation = true
    this.clearBoost()
    try {
      if (!PiPWindow.isPiPEnabled()) {
        this.tip('当前设备或媒体不支持画中画')
        return
      }
      let instance = this.pip
      if (!instance) {
        instance = await PiPWindow.create({
          context: this.context(), componentController: this.surface,
          templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
          contentWidth: Math.round(this.videoWidth || 1280), contentHeight: Math.round(this.videoHeight || 720)
        })
        if (!current() || this.hidden()) return
        this.attachPip(instance)
      }
      if (this.pipActive) {
        await instance.stopPiP()
      } else {
        this.syncPipSize()
        this.pipStarting = true
        await instance.startPiP()
        if (!current() || this.pip !== instance) {
          if (this.pip === instance) this.detachPip()
          await instance.stopPiP()
        }
      }
    } catch {
      if (this.pip && !this.pipActive) this.detachPip()
      if (current()) {
        this.pauseHidden()
        this.tip('画中画切换失败，请检查系统权限')
      }
    } finally {
      this.pipOperation = false
    }
  }

  private schedule(minutes: number): void {
    if (!this.sleepTimer) this.sleepTimer = new PlaybackSleepTimer()
    this.nap = minutes
    this.sleepTimer.start(minutes, () => {
      this.nap = 0
      this.resumeOnShow = false
      if (this.playing && !this.gone) this.toggle()
    })
    this.tip(minutes > 0 ? minutes.toString() + ' 分钟后暂停' : '定时已关闭')
  }

  private flip(name: string): void {
    this.fromSettings = this.panel === '设置' && name !== '设置'
    this.panel = this.panel === name ? '' : name
    this.autoHideControls()
    this.findingEpisode = false
    if (this.panel === '选集') this.searchEpisodes('')
  }

  private closePanel(): boolean {
    if (!this.panel) return false
    this.panel = ''
    this.fromSettings = false
    this.autoHideControls()
    return true
  }

  private resizePlayer(area: Area): void {
    const width = parseFloat(area.width.toString())
    const height = parseFloat(area.height.toString())
    if (!(width > 0 && height > 0 && Number.isFinite(width) && Number.isFinite(height))) return
    this.screenWidth = width
    this.screenHeight = height
    this.fitSurface()
    this.shortPlayer = height < 520
    this.sideWidth = width >= 640 && (width > height || width >= 840) ?
      Math.min(384, Math.max(292, Math.round(width * 0.41))) : 0
  }

  private sliderChange(dragging: boolean, value: number): void {
    if (this.drag || this.gone || !this.ready || this.error || this.hidden() || this.duration <= 0) {
      if (!this.drag) this.cancelScrub()
      return
    }
    if (!this.scrubbing) this.startTime = this.playhead
    this.scrubbing = dragging
    if (dragging) this.playhead = value
    else if (!this.seek(value)) this.playhead = this.startTime
  }

  private adjustLevel(value: number): boolean {
    if (this.drag === 'sun') return this.appearance?.setBrightness(this.displayId, value) ?? false
    const player = this.player
    if (!player || (player.state !== 'playing' && player.state !== 'paused' &&
      player.state !== 'prepared' && player.state !== 'completed')) return false
    try {
      player.setVolume(value)
      this.volume = value
      return true
    } catch { return false }
  }

  // Keep the dead zone centred on the original contact when a drag reverses.
  private dragDistance(offset: number, threshold: number): number {
    return Math.sign(offset) * Math.max(0, Math.abs(offset) - threshold)
  }

  private moveSurface(dx: number, dy: number): void {
    if (this.screenLocked || this.holding || !this.fingerDown || !this.player || !this.ready || this.panel || this.pipActive ||
      this.pipStarting || this.gone || this.error || this.hidden() || !this.screenWidth || !this.screenHeight ||
      !Number.isFinite(dx) || !Number.isFinite(dy)) return
    if (!this.drag) {
      if (this.scrubbing || !this.authorized()) return
      const axis = playbackDragAxis(dx, dy)
      if (!axis) return
      clearTimeout(this.levelTimer)
      this.levelKind = ''
      if (axis === 'seek') {
        if (this.duration <= 0) return
        this.drag = 'seek'
        this.startTime = this.playhead
        this.scrubbing = true
      } else {
        const left = this.originX < this.screenWidth / 2
        const start = left ? this.appearance?.brightness(this.displayId) : this.volume
        if (start === undefined) return
        this.drag = left ? 'sun' : 'volume'
        this.levelStart = start
      }
      touchFeedback()
    }
    if (this.drag === 'seek') {
      const span = playbackSeekSpan(this.duration / 1000) * 1000
      const delta = this.dragDistance(dx, 24) / this.screenWidth * span
      this.playhead = Math.min(this.duration, Math.max(0, this.startTime + delta))
      return
    }
    const next = this.levelStart - this.dragDistance(dy, 12) / (this.screenHeight * 0.7)
    const level = next === this.levelStart ? this.levelStart : Math.max(this.drag === 'sun' ? 0.01 : 0, Math.min(1, next))
    if (level !== (this.adjustingLevel ? this.levelValue : this.levelStart) && !this.adjustLevel(level)) return
    this.levelKind = this.drag
    this.levelValue = level
    this.adjustingLevel = true
  }

  private finishSurface(cancelled: boolean): void {
    const drag = this.drag
    this.drag = ''
    if (drag === 'seek' && this.scrubbing) {
      const commit = !cancelled && !this.gone && !this.error && !this.hidden()
      this.scrubbing = false
      if (!commit || this.playhead === this.startTime || !this.seek(this.playhead)) this.playhead = this.startTime
    }
    if (cancelled || this.adjustingLevel) {
      clearTimeout(this.levelTimer)
      this.adjustingLevel = false
      if (cancelled) this.levelKind = ''
      else this.levelTimer = setTimeout(() => { this.levelKind = '' }, 650)
    }
    if (drag && !cancelled) this.autoHideControls()
  }

  private backFromPlayer(): boolean {
    if (!this.screenLocked) return this.backToOptions() || this.closePanel()
    this.toggleScreenLock()
    return true
  }

  private toggleScreenLock(): void {
    if (!this.screenLocked && (this.isAudio || !this.ready || this.gone || this.error || this.panel || this.pipActive)) return
    this.finishSurface(true)
    this.cancelScrub()
    this.endHold(true)
    this.fingerDown = false
    this.screenLocked = !this.screenLocked
    touchFeedback()
    this.setControls(!this.screenLocked)
  }

  private tapSurface(twice: boolean): void {
    if (this.closePanel() || this.error || this.gone || !this.ready) return
    if (this.screenLocked) {
      this.setControls(!this.showControls)
      return
    }
    if (twice) this.toggle()
    else if (!this.isAudio) this.setControls(!this.showControls)
  }

  private setFrameMode(fill: boolean): void {
    this.fillScreen = fill
    this.zoom = 1
    this.fitSurface()
    this.closePanel()
  }

  private sourceLabel(): string {
    const lines = Math.round(Math.min(this.videoWidth, this.videoHeight))
    if (!Number.isFinite(lines) || lines <= 0 || this.screenWidth < 360) return '画面'
    return lines + 'P'
  }

  private openExternal(): void {
    if (this.protectedMedia() || !this.authorized()) return
    this.clearBoost()
    openOutside(this.context(), this.currentUrl, mimeOf(extension(this.currentTitle, this.currentUrl)))
      .then(() => { if (this.playing) this.toggle() })
      .catch(() => this.tip('没有可打开该地址的播放器'))
  }

  private panelLimit(): number {
    // Keep the heading and one safe margin outside the scrollable content.
    const available = this.screenHeight - this.safeTop - this.safeBottom
    return Math.max(88, this.sideWidth > 0 ? available - 96 :
      Math.min(available - 96, Math.round(available * 0.72)))
  }

  private panelTitle(): string {
    if (this.panel === '选集' && this.isAudio) return '播放列表'
    if (this.panel === '速度') return '倍速'
    if (this.panel === '设置') return '播放设置'
    if (this.panel === '字幕') return this.audioTracks.length ? '音轨与字幕' : '字幕'
    return this.panel
  }

  private backToOptions(): boolean {
    if (this.panel === '选集' && this.findingEpisode) {
      this.toggleEpisodeSearch()
      return true
    }
    if (!this.fromSettings || !this.panel) return false
    this.flip('设置')
    return true
  }

  private chooseRate(rate: number, held: boolean): void {
    if (held) {
      this.holdRate = rate
      return
    }
    this.speed = rate
    this.clearBoost()
    this.updateRate()
    this.closePanel()
  }

  @Builder
  private audioTransport() {
    Row() {
      Column() {
        PlayerLabel({ label: '定时', selected: this.nap > 0, action: () => this.flip('定时暂停') })
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Row({ space: this.screenWidth >= 380 ? 16 : 4 }) {
        if (this.screenWidth >= 298) {
          if (this.hasEpisodes()) {
            PlayerIcon({ fixed: true, label: '上一项', glyph: $r('sys.symbol.backward_end_fill'),
              available: this.adjacent(-1) >= 0, action: () => this.stepEpisode(-1) })
          } else {
            PlayerIcon({ fixed: true, label: '后退 10 秒', glyph: $r('sys.symbol.gobackward_10'),
              available: this.duration > 0, action: () => { this.seek(this.playhead - 10000) } })
          }
        }
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.playing ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
            .fontSize(28).fontColor(['#10151C'])
        }.id('audio-play-pause').attributeModifier(supportsPressLight() ? fixedLight : pressLight)
          .height(56).width(56).backgroundColor(Color.White)
          .accessibilityText(this.playing ? '暂停' : '播放').onClick(() => this.toggle())
        if (this.screenWidth >= 298) {
          if (this.hasEpisodes()) {
            PlayerIcon({ fixed: true, label: '下一项', glyph: $r('sys.symbol.forward_end_fill'),
              available: this.adjacent(1) >= 0, action: () => this.stepEpisode(1) })
          } else {
            PlayerIcon({ fixed: true, label: '前进 10 秒', glyph: $r('sys.symbol.goforward_10'),
              available: this.duration > 0, action: () => { this.seek(this.playhead + 10000) } })
          }
        }
      }
      Column() {
        PlayerLabel({ label: this.activeRate === 1 ? '倍速' : this.activeRate + '×',
          action: () => this.flip('速度') })
      }.layoutWeight(1).alignItems(HorizontalAlign.End)
    }.width('100%').constraintSize({ maxWidth: 630 }).alignItems(VerticalAlign.Center).enabled(this.ready)
  }

  @LocalBuilder
  private transport() {
    if (this.isAudio) {
      this.audioTransport()
    } else {
      this.videoTransport()
    }
  }

  @Builder
  private videoTransport() {
    Row({ space: this.sideWidth > 0 ? 4 : 0 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph(this.playing ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
          .fontSize(24).fontColor([Color.White])
      }.id('landscape-play-pause').attributeModifier(supportsPressLight() ? fixedLight : pressLight)
        .height(44).width(44).backgroundColor(Color.Transparent)
        .accessibilityText(this.playing ? '暂停' : '播放').onClick(() => this.toggle())
      if (this.hasEpisodes()) {
        if (this.sideWidth > 0 && this.adjacent(-1) >= 0) {
          PlayerIcon({ fixed: true, label: '上一集', glyph: $r('sys.symbol.backward_end_fill'),
            action: () => this.stepEpisode(-1) })
        }
        if (this.adjacent(1) >= 0 && this.screenWidth >= 320) {
          PlayerIcon({ fixed: true, label: '下一集', glyph: $r('sys.symbol.forward_end_fill'),
            action: () => this.stepEpisode(1) })
        }
        PlayerIcon({ fixed: true, label: '选集', glyph: $r('sys.symbol.list_bullet'),
          action: () => this.flip('选集') })
      }
    }.alignItems(VerticalAlign.Center).enabled(this.ready)
  }

  @LocalBuilder
  private toolsRow() {
    Row({ space: this.sideWidth > 0 ? 10 : 0 }) {
      PlayerLabel({ label: '字幕', action: () => this.flip('字幕') })
      PlayerLabel({ label: this.activeRate === 1 ? '倍速' : this.activeRate + '×',
        action: () => this.flip('速度') })
      if (this.screenWidth >= 292) {
        PlayerLabel({ label: this.sourceLabel(), action: () => this.flip('画面') })
      }
    }.alignItems(VerticalAlign.Center)
  }

  @LocalBuilder
  private headerActions() {
    Row({ space: this.sideWidth > 0 ? 14 : 8 }) {
      if (this.cloud && !this.download && this.onOriginal && this.screenWidth >= 320) {
        HeaderGlassControl({ label: this.originalTasks.includes(this.currentIndex) ? '已加入下载' : '下载原件',
          glyph: this.originalTasks.includes(this.currentIndex) ? $r('sys.symbol.checkmark') :
            $r('sys.symbol.arrow_down'), selected: this.originalTasks.includes(this.currentIndex),
          action: () => { if (!this.reservingOriginal) this.saveOriginal() } })
      }
      if (this.isAudio && this.hasEpisodes()) {
        HeaderGlassControl({ label: '播放列表', glyph: $r('sys.symbol.music_note_list'), action: () => this.flip('选集') })
      }
      if (!this.isAudio && this.ready && this.screenWidth >= 340) {
        HeaderGlassControl({ label: this.pipActive ? '回到应用' : '画中画',
          glyph: $r('sys.symbol.rectangle_on_rectangle'), selected: this.pipActive,
          action: () => { this.pictureInPicture() } })
      }
      if (online(this.currentUrl) && !this.protectedMedia() && this.screenWidth >= 360) {
        HeaderGlassControl({ label: '投屏', glyph: $r('sys.symbol.waveform_tv'), action: () => this.flip('投屏') })
      }
      if (!this.protectedMedia() && this.sideWidth > 0) {
        HeaderGlassControl({ label: '外部播放', glyph: $r('sys.symbol.share'), action: () => this.openExternal() })
      }
      HeaderGlassControl({ label: '更多', glyph: $r('sys.symbol.more'), action: () => this.flip('设置') })
    }.alignItems(VerticalAlign.Center)
  }

  @Builder
  private extraActions() {
    if (this.ready && (!this.isAudio || (this.duration > 0 && (this.hasEpisodes() || this.screenWidth < 298)))) {
      Row({ space: 8 }) {
        if (this.duration > 0) {
          Column() {
            ToolButton({ label: '后退 10 秒', glyph: $r('sys.symbol.gobackward_10'),
              action: () => { this.seek(this.playhead - 10000); this.closePanel() } })
          }.layoutWeight(1)
          Column() {
            ToolButton({ label: '前进 10 秒', glyph: $r('sys.symbol.goforward_10'),
              action: () => { this.seek(this.playhead + 10000); this.closePanel() } })
          }.layoutWeight(1)
        }
        if (!this.isAudio) {
          Column() {
            ToolButton({ label: '画面', glyph: $r('sys.symbol.aspectratio'), action: () => this.flip('画面') })
          }.layoutWeight(1)
          if (!this.protectedMedia() && !online(this.currentUrl)) {
            Column() {
              ToolButton({ label: '截图', glyph: $r('sys.symbol.camera'),
                action: () => { this.closePanel(); this.captureFrame() } })
            }.layoutWeight(1)
          }
        }
      }.width('100%')
    }
    if (!this.sideWidth && (!this.protectedMedia() || (!this.isAudio && this.ready && this.screenWidth < 340) ||
      (this.cloud && !this.download && this.onOriginal && this.screenWidth < 320))) {
      Column() {
        if (!this.isAudio && this.ready && this.screenWidth < 340) {
          OptionRow({ label: '画中画', glyph: $r('sys.symbol.rectangle_on_rectangle'),
            action: () => { this.closePanel(); this.pictureInPicture() } })
        }
        if (!this.protectedMedia()) {
          OptionRow({ label: '外部播放', glyph: $r('sys.symbol.share'),
            action: () => { this.closePanel(); this.openExternal() } })
          if (online(this.currentUrl) && this.screenWidth < 360) {
            OptionRow({ label: '投屏', glyph: $r('sys.symbol.waveform_tv'), action: () => this.flip('投屏') })
          }
        }
        if (this.cloud && !this.download && this.onOriginal && this.screenWidth < 320) {
          OptionRow({ label: this.originalTasks.includes(this.currentIndex) ? '已加入下载' : '下载原件',
            glyph: $r('sys.symbol.arrow_down'), selected: this.originalTasks.includes(this.currentIndex),
            action: () => { if (!this.reservingOriginal) this.saveOriginal() } })
        }
      }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF').clip(true)
    }
  }

  @Builder
  private settings() {
    this.extraActions()
    if ((this.isAudio ? this.ready : deviceInfo.deviceType === 'phone') || !this.protectedMedia() || this.activeMark) {
      Column() {
        if (this.isAudio && this.ready) {
          OptionRow({ label: this.audioTracks.length ? '音轨与字幕' : '字幕', glyph: this.audioTracks.length ?
            $r('sys.symbol.headphones') : $r('sys.symbol.text_bubble_left_2'), opensPage: true,
            insetLine: !this.protectedMedia() || !!this.activeMark, action: () => this.flip('字幕') })
        } else if (!this.isAudio && deviceInfo.deviceType === 'phone') {
          PlayerSwitch({ label: '随视频方向旋转', glyph: $r('sys.symbol.rectangle_portrait_rotate'),
            value: this.autoRotate, change: (value: boolean) => {
              this.autoRotate = value
              this.videoSize(this.videoWidth, this.videoHeight)
            } })
          if (!this.protectedMedia() || this.activeMark) {
            Divider().strokeWidth(0.5).color('#24FFFFFF').margin({ left: 48, right: 16 })
          }
        }
        if (!this.protectedMedia() || this.activeMark) {
          PlayerSwitch({ label: '记住播放进度', glyph: $r('sys.symbol.clock'), value: this.resumeEnabled,
            change: (value: boolean) => { this.resumeEnabled = value } })
        }
      }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF').clip(true)
    }
    Column() {
      SkipTime({ label: '跳过片头', seconds: this.intro, change: (value: number) => { this.intro = value } })
      Divider().strokeWidth(0.5).color('#24FFFFFF').margin({ left: 16, right: 16 })
      SkipTime({ label: '跳过片尾', seconds: this.outro, change: (value: number) => { this.outro = value } })
    }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF')
    if (!this.isAudio) {
      Column({ space: 8 }) {
        OptionTitle({ label: '定时暂停' })
        this.timerOptions()
      }.width('100%')
    }
  }

  @Builder
  private timerOptions() {
    Sections({ darkSurface: true, labels: ['关闭', '15 分', '30 分', '60 分'], selected: [0, 15, 30, 60].indexOf(this.nap),
      choose: (index: number) => {
        this.schedule([0, 15, 30, 60][index])
        if (this.panel === '定时暂停') this.closePanel()
      } })
  }

  @Builder
  private captionOptions() {
    if (this.audioTracks.length) {
      Column({ space: 8 }) {
        OptionTitle({ label: '音轨' })
        Column() {
          ForEach(this.audioTracks, (t: Track, i: number) => {
            OptionRow({ label: t.name, glyph: $r('sys.symbol.speaker_wave_2'), selected: this.selectedAudio === t.index,
              insetLine: i + 1 < this.audioTracks.length, action: () => this.selectTrack(t.index, false) })
          }, (t: Track, i: number) => i + ':' + t.index + ':' + t.name)
        }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF').clip(true)
      }.width('100%')
    }
    Column({ space: 8 }) {
      if (this.audioTracks.length || this.subTracks.length || this.autoAvailable) {
        OptionTitle({ label: '字幕来源' })
      }
      Column() {
        OptionRow({ label: '关闭字幕', glyph: $r('sys.symbol.xmark_circle'), insetLine: true,
          selected: !this.localSubtitle && this.sidecar < 0 && (!this.integratedSubtitles || this.selectedSubtitle < 0),
          action: () => { this.cancelCaptions(); this.useCaptions([], -1) } })
        ForEach(this.subTracks, (t: Track) => {
          OptionRow({ label: t.name, glyph: $r('sys.symbol.textformat'), insetLine: true,
            selected: this.integratedSubtitles && this.selectedSubtitle === t.index,
            action: () => this.selectTrack(t.index, true) })
        }, (t: Track) => t.index + ':' + t.name)
        OptionRow({ label: '本地字幕', glyph: $r('sys.symbol.folder'), selected: this.localSubtitle,
          insetLine: this.autoAvailable, action: () => { this.chooseSubtitle() } })
        if (this.autoAvailable) {
          PlayerSwitch({ label: '自动匹配同目录字幕', glyph: $r('sys.symbol.doc_text_badge_checkmark'),
            value: this.autoCaptions, change: (value: boolean) => {
              this.autoCaptions = value
              if (!value && this.automaticRead) this.cancelCaptions()
              if (value) {
                this.pendingAuto = true
                this.startAutoCaptions()
              }
            } })
        }
      }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF').clip(true)
    }.width('100%')
    Column({ space: 8 }) {
      if (this.audioTracks.length || this.subTracks.length || this.autoAvailable || this.sidecarNames.length) {
        OptionTitle({ label: '字幕显示' })
      }
      Column() {
        if (this.localSubtitle || this.sidecar >= 0) {
          PlayerAdjust({ label: '时间校正', text: this.delayLabel(), value: this.subtitleDelay,
            min: -10000, max: 10000, step: 100, change: (ms: number) => this.changeSubtitleDelay(ms) })
        }
        PlayerAdjust({ label: '距底部', text: this.subtitleBottom + '%', value: this.subtitleBottom,
          min: 0, max: 40, step: 1, change: (value: number) => { this.subtitleBottom = Math.round(value) } })
        PlayerAdjust({ label: '字号', text: this.subtitleSize.toString(), value: this.subtitleSize,
          min: 12, max: 36, step: 1, change: (value: number) => { this.subtitleSize = Math.round(value) } })
      }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF')
    }.width('100%')
    if (this.sidecarNames.length > 0) {
      Column({ space: 8 }) {
        Row({ space: 4 }) {
          Column() { OptionTitle({ label: '同目录字幕' }) }.layoutWeight(1)
          if (this.captionPages > 1) {
            PlayerIcon({ label: '上一页字幕', glyph: $r('sys.symbol.chevron_left'), available: this.captionPage > 0,
              action: () => this.showCaptionPage(this.captionPage - 1) })
            Text((this.captionPage + 1) + ' / ' + this.captionPages).fontSize(14).fontColor('#A6FFFFFF')
            PlayerIcon({ label: '下一页字幕', glyph: $r('sys.symbol.chevron_right'),
              available: this.captionPage + 1 < this.captionPages, action: () => this.showCaptionPage(this.captionPage + 1) })
          }
        }.width('100%')
        Column() {
          ForEach(this.sidecarNames, (name: string, index: number) => {
            OptionRow({ label: name, glyph: $r('sys.symbol.doc_text'), busy: this.loadingCaption === this.captionIndex(index),
              insetLine: index + 1 < this.sidecarNames.length, selected: this.sidecar === this.captionIndex(index),
              action: () => this.chooseSidecar(this.captionIndex(index)) })
          }, (name: string, index: number) => this.captionIndex(index) + ':' + name)
        }.width('100%').borderRadius(18).backgroundColor('#14FFFFFF').clip(true)
      }.width('100%')
    }
  }

  @Builder
  private episodes() {
    Column({ space: 10 }) {
      if (this.findingEpisode) {
        Search({ value: this.episodeQuery, placeholder: this.isAudio ? '搜索播放列表' : '搜索选集' })
          .backgroundColor('#1AFFFFFF').fontColor(Color.White).placeholderColor('#A6FFFFFF')
          .searchIcon({ color: '#A6FFFFFF', size: 18 }).height(40).width('100%').margin(0)
          .defaultFocus(true).onChange((value: string) => this.searchEpisodes(value))
      } else {
        Sections({ darkSurface: true, labels: ['默认', '正序', '倒序'], selected: this.episodeOrder,
          choose: (index: number) => this.reorder(index) })
      }
      if (this.episodeRows.length > 0) {
        Column() {
          EpisodeList({ rows: this.episodeRows, selected: this.currentIndex,
            now: this.episodeProgress(this.currentIndex), titleOf: (index: number) => this.playlist[index]?.title ?? '',
            progressOf: (index: number) => this.episodeProgress(index), choose: (index: number) => this.chooseEpisode(index) })
        }.width('100%').layoutWeight(1)
      } else {
        Text(this.isAudio ? '没有匹配的音频' : '没有匹配的选集').fontColor('#A6FFFFFF').fontSize(14).layoutWeight(1)
      }
    }.height(Math.min(this.panelLimit(), 66 + 52 * Math.max(1, this.episodeRows.length) + Math.max(0, this.episodeRows.length - 1) * 0.5))
      .padding({ left: 16, right: 16, bottom: 16 }).width('100%')
  }

  @Builder
  private options() {
    Scroll() {
      Column({ space: 12 }) {
        if (this.panel === '投屏' && !this.protectedMedia()) {
          CastPanel({ source: this.currentUrl, selected: this.$casting, onPlaying: () => {
            this.clearBoost()
            if (this.playing) this.toggle()
          } })
        } else if (this.panel === '速度') {
          PlaybackRates({ regular: RATES, held: HOLD_RATES, speed: this.speed, holdRate: this.holdRate,
            choose: (rate: number, held: boolean) => this.chooseRate(rate, held) })
        } else if (this.panel === '定时暂停') {
          this.timerOptions()
        } else if (this.panel === '画面') {
          Row({ space: 12 }) {
            Column() {
              FrameChoice({ selected: !this.fillScreen && this.zoom === 1, action: () => this.setFrameMode(false) })
            }.layoutWeight(1)
            Column() {
              FrameChoice({ fillWindow: true, selected: this.fillScreen && this.zoom === 1,
                action: () => this.setFrameMode(true) })
            }.layoutWeight(1)
          }.width('100%')
        } else if (this.panel === '设置') {
          this.settings()
        } else if (this.panel === '字幕') {
          this.captionOptions()
        }
      }.padding({ left: 16, right: 16, bottom: 16 }).width('100%').alignItems(HorizontalAlign.Start)
    }.constraintSize({ maxHeight: this.panelLimit() }).width('100%').align(Alignment.TopStart)
      .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
  }

  @Builder
  private dock() {
    WithTheme({ colorMode: ThemeColorMode.DARK }) {
      Column() {
        Row({ space: this.panel === '选集' ? 4 : 10 }) {
          if (this.fromSettings) {
            PlayerIcon({ label: '返回播放设置', glyph: $r('sys.symbol.chevron_left'), fixed: true,
              action: () => { this.backToOptions() } })
          }
          if (this.panel === '选集') {
            Column({ space: 1 }) {
              Text(this.panelTitle()).fontColor('#F2FFFFFF').fontWeight(FontWeight.Bold)
                .minFontSize(14).maxFontSize(18).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.episodeRows.length + (this.isAudio ? ' 项' : ' 集')).fontSize(12).fontColor('#A6FFFFFF')
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Row({ space: 4 }) {
              Text('连播').fontColor('#F2FFFFFF').fontSize(14)
              Toggle({ type: ToggleType.Switch, isOn: this.autoNext }).selectedColor('#317AF7')
                .accessibilityText('自动连播').onChange((value: boolean) => { this.autoNext = value })
            }
            PlayerIcon({ fixed: true, label: this.findingEpisode ? '结束搜索' : this.isAudio ? '搜索播放列表' : '搜索选集',
              glyph: this.findingEpisode ? $r('sys.symbol.list_bullet') : $r('sys.symbol.magnifyingglass'),
              action: () => this.toggleEpisodeSearch() })
          } else {
            Text(this.panelTitle()).fontSize(20).fontColor('#F2FFFFFF').fontWeight(FontWeight.Bold)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.panel === '画面' && this.videoWidth > 0 && this.videoHeight > 0) {
              Text(this.videoWidth + ' × ' + this.videoHeight).fontSize(14).fontColor('#A6FFFFFF')
                .maxLines(1).layoutWeight(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            } else {
              Blank()
            }
          }
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(18).fontColor(['#F2FFFFFF'])
          }.width(36).height(36).backgroundColor('#19FFFFFF')
            .attributeModifier(supportsPressLight() ? fixedLight : pressLight)
            .accessibilityText('关闭').onClick(() => { this.closePanel() })
        }.width('100%').height(60).padding({ left: this.fromSettings ? 4 : 20, right: 14 })
        if (this.panel === '选集') {
          this.episodes()
        } else {
          this.options()
        }
      }.width('100%').backgroundColor(this.sideWidth ? Color.Transparent : '#E61C1C1F')
    }
  }

  @Builder
  private floatingOptions() {
    Row().width('100%').height('100%').backgroundColor('#1A000000')
      .onClick(() => { this.closePanel() }).accessibilityLevel('no')
      .transition(TransitionEffect.OPACITY.animation({ duration: 160 }))
    Column() {
      this.dock()
    }.width(this.sideWidth).borderRadius(24).clip(true)
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, { colorMode: ThemeColorMode.DARK })
      .backgroundColor('#C91A1A1D').border({ width: 0.5, color: '#28FFFFFF', radius: 24 })
      .shadow(ShadowStyle.OUTER_DEFAULT_MD)
      .margin({ right: 16 + this.safeRight, bottom: 16 + this.safeBottom })
      .onTouch(() => {})
      .transition(TransitionEffect.translate({ x: 28 }).combine(TransitionEffect.OPACITY)
        .animation({ duration: 210, curve: Curve.EaseOut }))
  }

  @Builder
  private levelOverlay() {
    Row() {
      if (this.levelKind === 'volume') { Blank() }
      Column({ space: 8 }) {
        if (deviceInfo.sdkApiVersion >= 26 && this.screenHeight >= 260 &&
          (!this.showControls || this.screenHeight - this.safeTop - this.barHeight >= 200)) {
          PlayerLevelBar({ progress: this.levelValue, kind: this.levelKind, adjusting: this.adjustingLevel })
            .translate({ y: this.showControls ? Math.min(0, (this.safeTop + 54 - this.barHeight) / 2) : 0 })
        } else {
          SymbolGlyph(this.levelKind === 'sun' ? $r('sys.symbol.sun_max_fill') : $r('sys.symbol.speaker_wave_2_fill'))
            .fontColor([Color.White]).fontSize(20)
          Progress({ value: this.levelValue * 100, total: 100, type: ProgressType.Linear })
            .width(68).color(Color.White).backgroundColor('#55FFFFFF')
          Text(Math.round(this.levelValue * 100) + '%').fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor(Color.White).padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(14).backgroundColor('#99000000')
        }
      }
      if (this.levelKind === 'sun') { Blank() }
    }.width('100%').padding({ left: 36 + this.safeLeft, right: 36 + this.safeRight })
      .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private playbackOverlay() {
    if (this.levelKind) {
      this.levelOverlay()
    } else if (this.scrubbing) {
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
    if (this.locked && !this.screenLocked && !this.scrubbing && !this.levelKind && !this.panel) {
      Column() {
        Button() {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.lock_fill')).fontSize(14).fontColor([Color.White])
            Text(this.activeRate + '×').fontSize(14).fontColor(Color.White)
          }
        }.attributeModifier(pressLight).height(40).backgroundColor('#AD303033').padding({ left: 14, right: 14 })
          .accessibilityText('取消倍速锁定').onClick(() => { this.clearBoost() })
      }.alignItems(HorizontalAlign.End).width('100%').height('100%')
        .padding({ top: this.safeTop + (this.showControls || this.isAudio ? 60 : 12), right: this.safeRight + 12 })
        .hitTestBehavior(HitTestMode.None)
    }
  }

  @Builder
  private screen() {
    Stack() {
      if (this.inlineSurface) {
        XComponent({ type: XComponentType.SURFACE, id: 'wenxi-screen', controller: this.surface })
          .width(this.frame.width || '100%').height(this.frame.height || '100%')
          .scale({ x: this.zoom, y: this.zoom })
          .onLoad(() => { if (!this.gone) this.load(this.currentUrl, this.currentTitle) })
      } else {
        NodeContainer(this.host()).id('player-surface')
          .width(this.frame.width || '100%').height(this.frame.height || '100%')
          .scale({ x: this.zoom, y: this.zoom })
          .onAppear(() => { this.startSurface() })
      }
      if (this.isAudio && this.ready && !this.error) {
        Column() {
          AudioStage({ title: this.currentTitle, format: extension(this.currentTitle, this.currentUrl),
            availableWidth: this.screenWidth - this.safeLeft - this.safeRight - 48,
            availableHeight: this.screenHeight - this.safeTop - 64 - Math.max(this.barHeight, 130 + this.safeBottom) })
        }.width('100%').height('100%').justifyContent(FlexAlign.Center)
          .padding({ left: this.safeLeft + 24, right: this.safeRight + 24, top: this.safeTop + 64,
            bottom: Math.max(this.barHeight, 130 + this.safeBottom) })
          .linearGradient({ direction: GradientDirection.Bottom,
            colors: [['#172D4B', 0], ['#101D30', 0.48], ['#070B12', 1]] })
          .hitTestBehavior(HitTestMode.None)
      }
      if (this.caption.length > 0) {
        Column() {
          Text(this.caption).fontColor(Color.White).fontSize(this.subtitleSize).padding(5)
            .backgroundColor('#99000000').textAlign(TextAlign.Center)
            .margin({ bottom: Math.max(Math.round(this.screenHeight * this.subtitleBottom / 100),
            this.showControls && !this.screenLocked && !this.panel ? Math.max(0, this.barHeight - 10) : 0) })
        }.width('100%').height('100%').justifyContent(FlexAlign.End)
      }
      if (this.error.length > 0) {
        Column() {
          MediaNotice({ message: this.error, actionLabel: this.retryAllowed ? '重试' : '返回传输', action: () => {
            if (this.retryAllowed) this.load(this.currentUrl, this.currentTitle, true)
            else this.onClose()
          } })
        }.width('100%').height('100%').backgroundColor('#E5000000')
          .padding({ top: this.safeTop + 64, bottom: this.safeBottom + 12,
            left: this.safeLeft + 24, right: this.safeRight + 24 })
      } else if (this.playbackDelayed && !this.screenLocked) {
        MediaAction({ action: () => { this.load(this.currentUrl, this.currentTitle, true) } })
      } else if (!this.ready) {
        LoadingProgress().color('#97B9FF').width(44).height(44)
      }
      if (this.ready) {
        this.playbackOverlay()
      }
    }.height('100%').width('100%').backgroundColor(Color.Black).clip(true)
    .onTouch((event: TouchEvent) => this.screenTouch(event))
    .gesture(GestureGroup(GestureMode.Exclusive,
      PinchGesture().onActionStart(() => { this.startZoom = this.zoom })
        .onActionUpdate((event: GestureEvent) => {
          if (!this.screenLocked && !this.panel && !this.isAudio && this.ready) {
            this.zoom = Math.max(1, Math.min(4, event.scale * this.startZoom))
          }
        }),
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 8 })
        .onActionStart((event: GestureEvent) => { this.moveSurface(event.offsetX, event.offsetY) })
        .onActionUpdate((event: GestureEvent) => { this.moveSurface(event.offsetX, event.offsetY) })
        .onActionEnd(() => { this.finishSurface(false) })
        .onActionCancel(() => { this.finishSurface(true) }),
      LongPressGesture({ duration: 500 }).onAction(() => { this.beginHold() })
        .onActionEnd(() => this.endHold(false)).onActionCancel(() => this.endHold(true)),
      TapGesture({ count: 2 }).onAction(() => { this.tapSurface(true) }),
      TapGesture().onAction(() => { this.tapSurface(false) })
    ))
  }

  build() {
    if (this.preview && !this.download) {
      DocumentPreview({ title: this.title, url: this.url, headers: this.headers, bytes: this.bytes, cloud: this.cloud,
        valid: this.checkAccount, refresh: this.refresh, onClose: this.onClose, onCopyText: this.onCopyText,
        canDownload: this.cloud && !!this.onOriginal, saving: this.reservingOriginal, document: this.document,
        added: this.originalTasks.includes(-1), onOriginal: (document: DocumentReceipt) => this.saveOriginal(document) })
    } else {
      Stack({ alignContent: Alignment.BottomEnd }) {
        this.screen()
        if (this.panel && this.sideWidth > 0) {
          this.floatingOptions()
        } else if (!this.panel && (this.showControls || this.error.length > 0 || this.isAudio)) {
          VideoControls({ title: this.isAudio && this.ready && !this.error ? '音频播放' : this.currentTitle,
            audioOnly: this.isAudio, currentTime: this.playhead, duration: this.duration,
            bufferedUntil: this.bufferedUntil, ready: this.ready && !this.error,
            wide: this.sideWidth > 0, safeLeft: this.safeLeft, safeTop: this.safeTop,
            safeRight: this.safeRight, safeBottom: this.safeBottom,
            onClose: () => this.onClose(), transport: this.transport,
            tools: this.toolsRow, headerActions: this.headerActions, locked: this.screenLocked,
            lockable: this.ready && !this.isAudio && !this.error, onToggleLock: () => this.toggleScreenLock(),
            onSeekBarInteract: (active: boolean, value: number) => this.sliderChange(active, value),
            onSeekCancel: () => this.cancelScrub(),
            onBarHeight: (height: number) => { if (height > 0) this.barHeight = height }
          })
        }
      }.width('100%').height('100%').backgroundColor(Color.Black)
      .bindSheet(!!this.panel && this.sideWidth === 0, this.dock(), {
        height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM, showClose: false, dragBar: true,
        backgroundColor: '#1C1C1F', systemMaterial: sheetMaterial(),
        onWillDismiss: (event: DismissSheetAction) => {
          if (this.sideWidth > 0 || !this.panel) { event.dismiss(); return }
          if (this.backToOptions()) return
          event.dismiss()
          this.closePanel()
        }
      })
      .onAreaChange((_old: Area, area: Area) => this.resizePlayer(area))
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) clearTimeout(this.controlsTimer)
        if (event.type === TouchType.Up || event.type === TouchType.Cancel) this.autoHideControls()
      })
    }
  }
}
