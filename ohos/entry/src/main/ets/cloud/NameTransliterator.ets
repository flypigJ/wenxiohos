import { i18n } from '@kit.LocalizationKit'

let converter: i18n.Transliterator | undefined = undefined
let initialized = false

// Normalize traditional phrases before transliteration. The native dictionary
// can then resolve the same pronunciation for both scripts, e.g. 重庆 and 重慶.
export function namePinyin(han: string): string {
  if (!initialized) {
    initialized = true
    for (const id of ['Hant-Hans;Han-Latin;Latin-ASCII', 'Any-Latn;Latin-Ascii']) {
      try {
        converter = i18n.Transliterator.getInstance(id)
        if (converter) break
      } catch {}
    }
  }
  try { return converter?.transform(han) || han }
  catch { return han }
}
