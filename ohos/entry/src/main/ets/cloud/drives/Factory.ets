import { Adapter, Login } from './Protocol'
import { DriveTransport } from './Transport'
import { DriveV1 } from './DriveV1'
import { Pan123 } from './Pan123'
import { RecordDisk } from './RecordDisk'
import { Tianyi } from './Tianyi'
import { Mobile } from './Mobile'
import { Wopan } from './Wopan'
import { Weiyun } from './Weiyun'
import { Aliyun } from './Aliyun'
import { Guangya } from './Guangya'

export function createAdapter(login: Login): Adapter {
  const port = new DriveTransport(login)
  switch (login.platform) {
    case 'xunlei':
    case 'pikpak': return new DriveV1(login, port)
    case 'guangya': return new Guangya(login, port)
    case 'pan123': return new Pan123(login, port)
    case 'feijipan':
    case 'ilanzou': return new RecordDisk(login, port)
    case 'tianyi': return new Tianyi(login, port)
    case 'c139': return new Mobile(login, port)
    case 'wopan': return new Wopan(login, port)
    case 'weiyun': return new Weiyun(login, port)
    case 'aliyun': return new Aliyun(login, port)
    default: throw new Error('不支持此网盘')
  }
}
