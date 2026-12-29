// Based on MeshArc's FileKindCatalog. See resources/rawfile/MeshArc-LICENSE.txt.
import { image } from '@kit.ImageKit'
import { fileType } from './Files'
import { protectedThumbnail } from './ThumbnailReader'
import { ThumbnailSession } from './ThumbnailSession'

function folderBadge(name: string): Resource | undefined {
  switch (name.toLowerCase()) {
    case 'download': case 'downloads': case '下载': return $r('app.media.taildrive_folder_download')
    case 'documents': case 'document': case '文档': return $r('app.media.taildrive_folder_document')
    case 'photos': case 'pictures': case 'dcim': case '图片': case '相机上传': case '相册': case '图库': return $r('app.media.taildrive_folder_picture')
    case 'music': case '音乐': return $r('app.media.taildrive_folder_music')
    case 'videos': case 'movies': case '视频': return $r('app.media.taildrive_folder_video')
    case 'desktop': case '桌面': return $r('app.media.taildrive_folder_desktop')
    default: return undefined
  }
}

function fileIcon(name: string): Resource {
  const extension = fileType(name)
  switch (extension) {
    case '7z': return $r('app.media.ic_light_7z')
    case 'amr': return $r('app.media.ic_light_amr')
    case 'ape': return $r('app.media.ic_light_ape')
    case 'app': return $r('app.media.ic_light_app')
    case 'caj': return $r('app.media.ic_light_caj')
    case 'ics': case 'ical': case 'calendar': return $r('app.media.ic_light_calendar')
    case 'chm': return $r('app.media.ic_light_chm')
    case 'connect': case 'connection': return $r('app.media.ic_light_connect')
    case 'crdownload': case 'download': case 'part': case 'partial': return $r('app.media.ic_light_download')
    case 'dwg': return $r('app.media.ic_light_dwg')
    case 'dxf': return $r('app.media.ic_light_dxf')
    case 'eddx': return $r('app.media.ic_light_eddx')
    case 'eml': case 'emlx': case 'msg': return $r('app.media.ic_light_eml')
    case 'emmx': return $r('app.media.ic_light_emmx')
    case 'xls': case 'xlsx': case 'xlsm': case 'xlsb': case 'csv': case 'et':
    case 'ett': case 'ods': return $r('app.media.ic_light_excel')
    case 'exe': case 'msi': case 'com': return $r('app.media.ic_light_exe')
    case 'flac': return $r('app.media.ic_light_flac')
    case 'gz': case 'gzip': case 'tgz': return $r('app.media.ic_light_gz')
    case 'hdoc': return $r('app.media.ic_light_hdoc')
    case 'hinote': return $r('app.media.ic_light_hinote')
    case 'htm': return $r('app.media.ic_light_htm')
    case 'html': case 'xhtml': case 'mht': case 'mhtml': return $r('app.media.ic_light_html')
    case 'kdh': return $r('app.media.ic_light_kdh')
    case 'log': return $r('app.media.ic_light_log')
    case 'm4a': return $r('app.media.ic_light_m4a')
    case 'mp3': return $r('app.media.ic_light_mp3')
    case 'aac': case 'midi': case 'mid': case 'ogg': case 'opus': return $r('app.media.ic_light_music')
    case 'nh': return $r('app.media.ic_light_nh')
    case 'hap': case 'hsp': case 'har': case 'apk': case 'aab': case 'ipa': return $r('app.media.ic_light_other_app')
    case 'pdf': return $r('app.media.ic_light_pdf')
    case 'jpg': case 'jpeg': case 'png': case 'gif': case 'webp': case 'bmp':
    case 'heic': case 'heif': case 'dng': case 'svg': case 'avif': case 'tif':
    case 'tiff': return $r('app.media.ic_light_picture')
    case 'ppt': case 'pptx': case 'pptm': case 'pps': case 'ppsx': case 'dps':
    case 'dpt': case 'odp': return $r('app.media.ic_light_ppt')
    case 'rar': return $r('app.media.ic_light_rar')
    case 'tar': return $r('app.media.ic_light_tar')
    case 'teb': return $r('app.media.ic_light_teb')
    case 'md': case 'markdown': case 'tsv': case 'json': case 'json5': case 'jsonl':
    case 'toml': case 'yaml': case 'yml': case 'ini': case 'conf': case 'cfg':
    case 'properties': case 'env': case 'sql': case 'sh': case 'ps1': case 'bat':
    case 'cmd': case 'py': case 'js': case 'jsx': case 'ts': case 'tsx':
    case 'ets': case 'css': case 'java': case 'kt': case 'swift': case 'go':
    case 'rs': case 'c': case 'cc': case 'cpp': case 'h': case 'hpp': return $r('app.media.ic_light_text')
    case 'txt': return $r('app.media.ic_light_txt')
    case 'mp4': case 'mov': case 'm4v': case '3gp': case '3g2': case 'mkv':
    case 'webm': case 'avi': case 'm3u8': case 'flv': case 'wmv': case 'mpeg':
    case 'mpg': case 'rmvb': return $r('app.media.ic_light_video')
    case 'wav': return $r('app.media.ic_light_wav')
    case 'wma': return $r('app.media.ic_light_wma')
    case 'doc': case 'docx': case 'docm': case 'dot': case 'dotx': case 'wps':
    case 'wpt': case 'odt': case 'rtf': return $r('app.media.ic_light_word')
    case 'xml': case 'xsl': case 'xslt': return $r('app.media.ic_light_xml')
    case 'zip': return $r('app.media.ic_light_zip')
    case 'bz2': case 'xz': case 'zst': case 'lz': case 'lz4': case 'cab':
    case 'iso': case 'dmg': return $r('app.media.ic_light_zip_1')
    case '': return $r('app.media.ic_light_unknow')
    default: return $r('app.media.ic_light_other')
  }
}

// Keep the folder silhouette even when a directory is named after a file type.
// The small mark uses the source image's alpha as a stencil.
const folderStamp = new ColorFilter([
  0, 0, 0, 0, 0.75,
  0, 0, 0, 0, 0.45,
  0, 0, 0, 0, 0.06,
  0, 0, 0, 0.29, 0
])

@Component
struct AccountThumbnailImage {
  @Prop @Watch('reload') url: string = ''
  @Prop name: string = ''
  @Prop extent: number = 38
  session?: ThumbnailSession
  @State private frame?: image.PixelMap = undefined
  private unsubscribe?: () => void

  aboutToAppear(): void { this.reload() }
  aboutToDisappear(): void { this.unsubscribe?.() }

  private reload(): void {
    this.unsubscribe?.()
    this.frame = undefined
    this.unsubscribe = this.session?.watch(this.url, (next: image.PixelMap | undefined) => { this.frame = next })
  }

  build() {
    if (this.frame) {
      Image(this.frame).width(this.extent).height(this.extent)
        .objectFit(ImageFit.Cover).borderRadius(this.extent > 60 ? 12 : 7).draggable(false)
    } else {
      Image(fileIcon(this.name)).width(this.extent).height(this.extent).objectFit(ImageFit.Contain).draggable(false)
    }
  }
}

@Component
export struct FileGlyph {
  @Prop name: string = ''
  @Prop folder: boolean = false
  @Prop extent: number = 38
  @Prop thumbnail: string = ''
  previews?: ThumbnailSession

  build() {
    Stack() {
      if (this.folder) {
        Image($r('app.media.cloud_folder')).objectFit(ImageFit.Contain)
          .width(this.extent).height(this.extent).draggable(false)
        if (folderBadge(this.name)) {
          Image(folderBadge(this.name)).objectFit(ImageFit.Contain)
            .width(this.extent * 0.41).height(this.extent * 0.41)
            .colorFilter(folderStamp).translate({ y: this.extent * 0.09 }).draggable(false)
        }
      } else if (this.thumbnail && protectedThumbnail(this.thumbnail)) {
        AccountThumbnailImage({ url: this.thumbnail, name: this.name, extent: this.extent, session: this.previews })
      } else if (this.thumbnail) {
        Image(this.thumbnail).alt(fileIcon(this.name)).width(this.extent).height(this.extent)
          .sourceSize({ width: this.extent * 3, height: this.extent * 3 })
          .objectFit(ImageFit.Cover).borderRadius(this.extent > 60 ? 12 : 7).draggable(false)
      } else {
        Image(fileIcon(this.name)).width(this.extent).height(this.extent).objectFit(ImageFit.Contain).draggable(false)
        if (['hap', 'hsp', 'har', 'apk', 'aab', 'ipa'].includes(fileType(this.name))) {
          SymbolGlyph($r('sys.symbol.square_grid_2x2')).fontSize(this.extent * 0.42)
            .fontColor([Color.White]).translate({ y: this.extent * 0.07 })
        }
      }
    }.width(this.extent).height(this.extent).accessibilityLevel('no-hide-descendants')
      .hitTestBehavior(HitTestMode.None)
  }
}
