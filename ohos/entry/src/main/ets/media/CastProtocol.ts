export interface Renderer {
  name: string
  host: string
  control: string
  service: string
}

export function localHost(host: string): boolean {
  const octets = host.split('.')
  if (octets.length !== 4) {
    return false
  }
  for (let n of octets) {
    if (!new RegExp('^(0|[1-9][0-9]{0,2})$').test(n) || Number(n) > 255) {
      return false
    }
  }
  return octets[0] === '10' || (octets[0] === '192' && octets[1] === '168') ||
    (octets[0] === '172' && Number(octets[1]) >= 16 && Number(octets[1]) <= 31)
}

// The SSDP sender must also host the descriptor and the AVTransport endpoint.
export function receiverURL(address: string, sender: string): boolean {
  const m = new RegExp('^http://([0-9.]+)(?::([0-9]{1,5}))?(/[^\\s\\\\#]*)?$').exec(address)
  return m !== null && m[1] === sender && localHost(sender) &&
    (m[2] === undefined || (Number(m[2]) > 0 && Number(m[2]) <= 65535))
}

export function xmlValue(xml: string, tag: string): string {
  const parts = new RegExp('<(?:[a-z0-9_-]+:)?' + tag + '(?:\\s[^>]*)?>([^<]+)</(?:[a-z0-9_-]+:)?' +
    tag + '>', 'i').exec(xml)
  return parts ? parts[1].trim().replace(new RegExp('&amp;', 'g'), '&') : ''
}

export function xmlEscape(input: string): string {
  return input.replace(new RegExp('&', 'g'), '&amp;').replace(new RegExp('<', 'g'), '&lt;')
    .replace(new RegExp('>', 'g'), '&gt;').replace(new RegExp('"', 'g'), '&quot;')
    .replace(new RegExp("'", 'g'), '&apos;')
}

export function parseDevice(body: string, descriptor: string, host: string): Renderer | undefined {
  if (!receiverURL(descriptor, host)) {
    return undefined
  }
  const sections = body.split(new RegExp('<(?:[A-Za-z0-9_-]+:)?service>', 'i'))
  for (let part of sections) {
    const service = xmlValue(part, 'serviceType')
    if (!new RegExp('^urn:schemas-upnp-org:service:AVTransport:[1-9][0-9]?$').test(service)) {
      continue
    }
    const endpoint = xmlValue(part, 'controlURL')
    if (!endpoint || endpoint.startsWith('//') || endpoint.includes('\\')) {
      continue
    }
    const origin = descriptor.split('/').slice(0, 3).join('/')
    let control = endpoint
    if (endpoint.startsWith('/')) {
      control = origin + endpoint
    } else if (!endpoint.includes(':')) {
      const base = descriptor === origin ? origin + '/' : descriptor
      control = base.substring(0, base.lastIndexOf('/') + 1) + endpoint
    }
    if (receiverURL(control, host)) {
      return { name: xmlValue(body, 'friendlyName').slice(0, 48) || 'DLNA', host: host, control: control, service: service }
    }
  }
  return undefined
}
