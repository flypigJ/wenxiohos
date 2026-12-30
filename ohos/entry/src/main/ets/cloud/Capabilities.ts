// A personal file manager requires a concrete, signed-in adapter. Public listing is independent.
export function nativeManagement(platform: string): boolean {
  return ['quark', 'uc', 'pan115', 'baidu', 'ctfile', 'lanzou',
    'xunlei', 'pikpak', 'guangya', 'pan123', 'feijipan', 'ilanzou', 'tianyi', 'c139',
    'wopan', 'weiyun', 'aliyun'].includes(platform)
}

export function personalDownload(platform: string): boolean {
  return nativeManagement(platform)
}

// Only these upstream providers implement an explicit share save. Download
// support and personal-drive management are independent capabilities.
export function shareRestore(platform: string): boolean {
  return ['quark', 'uc', 'pan115', 'baidu', 'aliyun', 'pan123', 'feijipan',
    'tianyi', 'c139', 'xunlei', 'pikpak', 'guangya'].includes(platform)
}

export function shareDownload(platform: string): boolean {
  return ['quark', 'uc', 'baidu', 'pan115', 'lanzou', 'xunlei', 'ctfile', 'guangya', 'tianyi', 'wopan', 'feijipan'].includes(platform)
}

// Share transfer is a separate capability. Never treat every "save"
// implementation (e.g. 115 and Tianyi) as permission to create copies.
export function temporaryDownload(platform: string): boolean {
  return ['quark', 'uc', 'baidu', 'aliyun', 'pan123', 'c139', 'xunlei', 'pikpak', 'guangya'].includes(platform)
}
