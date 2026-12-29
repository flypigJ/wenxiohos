// A personal file manager requires a concrete, signed-in adapter. Public listing is independent.
export function nativeManagement(platform: string): boolean {
  return ['quark', 'uc', 'pan115', 'baidu', 'ctfile', 'lanzou',
    'xunlei', 'pikpak', 'guangya', 'pan123', 'feijipan', 'ilanzou', 'tianyi', 'c139',
    'wopan', 'weiyun', 'aliyun'].includes(platform)
}

export function personalDownload(platform: string): boolean {
  return nativeManagement(platform)
}

export function shareDownload(platform: string): boolean {
  return ['quark', 'uc', 'baidu', 'pan115', 'lanzou', 'xunlei', 'ctfile', 'guangya', 'tianyi', 'wopan', 'feijipan'].includes(platform)
}
