// A personal file manager requires a concrete, signed-in adapter. Public listing is independent.
export function nativeManagement(platform: string): boolean {
  return ['quark', 'uc', 'pan115', 'baidu', 'ctfile', 'lanzou'].includes(platform)
}
