import { pressLight } from '../core/TouchLight'
import { rcp } from '@kit.RemoteCommunicationKit'
import { socket } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { Renderer, receiverURL, xmlEscape, parseDevice } from './CastProtocol'

const PROBE = 'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\n' +
  'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n'

async function callDevice(endpoint: string, address: string, header: string = '', body: string = ''): Promise<string> {
  if (!receiverURL(endpoint, address)) {
    throw new Error('设备地址无效')
  }
  const session = rcp.createSession({ requestConfiguration: {
    proxy: 'no-proxy', transfer: { autoRedirect: false, timeout: { connectMs: 3000, transferMs: 6500 } }
  } })
  try {
    const request = header.length === 0 ? new rcp.Request(endpoint, 'GET') :
      new rcp.Request(endpoint, 'POST', { 'Content-Type': 'text/xml; charset="utf-8"', 'SOAPACTION': header }, body)
    const storage = new Uint8Array(256 * 1024)
    let used = 0
    request.destination = (chunk: ArrayBuffer) => {
      if (used + chunk.byteLength > storage.length) {
        session.cancel()
        return
      }
      storage.set(new Uint8Array(chunk), used)
      used += chunk.byteLength
    }
    const response = await session.fetch(request)
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw new Error('设备没有接受请求')
    }
    return util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used))
  } finally {
    session.close()
  }
}

async function action(device: Renderer, command: string, args: string = ''): Promise<void> {
  const envelope = '<?xml version="1.0" encoding="utf-8"?>' +
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" ' +
    's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>' +
    '<u:' + command + ' xmlns:u="' + device.service + '"><InstanceID>0</InstanceID>' +
    args + '</u:' + command + '></s:Body></s:Envelope>'
  await callDevice(device.control, device.host, '"' + device.service + '#' + command + '"', envelope)
}

@Component
export struct CastPanel {
  @Prop source: string
  onPlaying: () => void = () => {}
  @State private devices: Renderer[] = []
  @State private scanning: boolean = false
  @Link selected: Renderer | undefined
  @State private message: string = ''
  @State private busy: boolean = false
  private listeners?: socket.UDPSocket
  private revision: number = 0
  private alarm: number = -1

  aboutToAppear(): void {
    this.discover()
  }

  aboutToDisappear(): void {
    this.revision++
    this.closeSocket()
  }

  private closeSocket(): void {
    clearTimeout(this.alarm)
    if (this.listeners !== undefined) {
      this.listeners.close().catch(() => {})
      this.listeners = undefined
    }
    this.scanning = false
  }

  private async discover(): Promise<void> {
    this.closeSocket()
    const epoch = ++this.revision
    this.devices = []
    this.scanning = true
    this.message = ''
    const visited = new Set<string>()
    try {
      const udp = socket.constructUDPSocketInstance()
      this.listeners = udp
      udp.on('message', (info: socket.SocketMessageInfo) => {
        const sender = info.remoteInfo.address
        if (epoch !== this.revision || info.message.byteLength > 8192 || visited.size >= 16) {
          return
        }
        const data = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(info.message))
        const result = new RegExp('(?:^|\\n)location:[ \\t]*([^\\r\\n]+)', 'i').exec(data)
        if (!result) {
          return
        }
        const endpoint = result[1].trim()
        if (!receiverURL(endpoint, sender) || visited.has(endpoint)) {
          return
        }
        visited.add(endpoint)
        callDevice(endpoint, sender).then((xml: string) => {
          const device = parseDevice(xml, endpoint, sender)
          if (device !== undefined && epoch === this.revision &&
            !this.devices.some((d: Renderer) => d.control === device.control)) {
            this.devices.push(device)
          }
        }).catch(() => {})
      })
      await udp.bind({ address: '0.0.0.0', port: 0, family: 1 })
      await udp.send({ address: { address: '239.255.255.250', port: 1900, family: 1 }, data: PROBE })
      if (epoch === this.revision) {
        this.alarm = setTimeout(() => { this.closeSocket() }, 3500)
      }
    } catch (_) {
      if (epoch === this.revision) {
        this.closeSocket()
        this.message = '搜索失败，请确认设备连接到同一局域网'
      }
    }
  }

  private async playTo(device: Renderer, source: string): Promise<void> {
    if (this.busy || source !== this.source || !new RegExp('^https?://[^/@\\s]+(?:/|$)', 'i').test(source)) {
      this.message = '请选择可直接播放的网络地址'
      return
    }
    this.busy = true
    this.message = '连接中'
    const epoch = this.revision
    try {
      await action(device, 'SetAVTransportURI', '<CurrentURI>' + xmlEscape(source) +
        '</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>')
      if (epoch === this.revision) {
        this.selected = device
        await action(device, 'Play', '<Speed>1</Speed>')
        if (epoch === this.revision) {
          this.onPlaying()
          this.message = '已发送到 ' + device.name
        }
      }
    } catch (_) {
      this.message = '投屏失败。请确认电视支持该格式并能访问此链接'
    } finally {
      this.busy = false
    }
  }

  private confirm(device: Renderer): void {
    const target = this.source
    const epoch = this.revision
    this.getUIContext().showAlertDialog({
      title: '投屏到 ' + device.name + '？',
      message: '接收设备地址为 ' + device.host +
        '。将发送完整播放链接，可能包含临时访问凭据。请仅选择自己信任的设备。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '发送并播放', action: () => { if (epoch === this.revision) { this.playTo(device, target) } } }
    })
  }

  private async control(command: string): Promise<void> {
    if (this.selected === undefined || this.busy) {
      return
    }
    this.busy = true
    try {
      await action(this.selected, command, command === 'Play' ? '<Speed>1</Speed>' : '')
      this.message = command === 'Stop' ? '投屏已停止' : (command === 'Pause' ? '投屏已暂停' : '已继续播放')
      if (command === 'Stop') {
        this.selected = undefined
      }
    } catch (_) {
      this.message = '电视未响应，请检查连接'
    } finally {
      this.busy = false
    }
  }

  build() {
    Column({ space: 8 }) {
      Row() {
        Text('投屏设备').fontWeight(FontWeight.Medium).fontSize(18).fontColor(Color.White).layoutWeight(1)
        Button(this.scanning ? '搜索中' : '重新搜索').attributeModifier(pressLight).fontSize(13).height(32)
          .enabled(!this.scanning && !this.busy).onClick(() => { this.discover() })
      }.width('100%')
      if (this.message || (!this.scanning && this.devices.length === 0)) {
        Text(this.message || '未找到电视，请确认已开启 DLNA 并连接同一 Wi-Fi')
          .fontColor('#B9CAE2').fontSize(14)
      }
      if (this.selected !== undefined) {
        Row({ space: 10 }) {
          Button('暂停').attributeModifier(pressLight).onClick(() => { this.control('Pause') })
          Button('继续').attributeModifier(pressLight).onClick(() => { this.control('Play') })
          Button('停止').attributeModifier(pressLight).onClick(() => { this.control('Stop') })
        }.enabled(!this.busy)
      }
      ForEach(this.devices, (device: Renderer) => {
        Row({ space: 10 }) {
          Column({ space: 4 }) {
            Text(device.name).maxLines(2).fontSize(16).fontColor(Color.White)
            Text(device.host).fontSize(13).fontColor('#BBBBBF')
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([Color.White])
        }.width('100%').padding(14).backgroundColor('#38383C').borderRadius(16)
          .accessibilityGroup(true).enabled(!this.busy).onClick(() => this.confirm(device))
      })
    }.width('100%').alignItems(HorizontalAlign.Start)
  }
}
