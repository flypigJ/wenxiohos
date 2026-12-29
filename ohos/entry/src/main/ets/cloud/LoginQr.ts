import { Bounds } from './CodePixels'

// Only the personal-drive sign-in screen may ask an official site to open its
// own QR tab. The page helper never submits a form or reads login fields.
const approved: Record<string, string[]> = {
  'quark': ['pan.quark.cn', 'pass.quark.cn', 'passport.quark.cn', 'account.quark.cn'],
  'uc': ['drive.uc.cn', 'fast.uc.cn', 'pass.uc.cn', 'account.uc.cn'],
  'pan115': ['115.com', 'www.115.com', 'passport.115.com'],
  'baidu': ['pan.baidu.com', 'passport.baidu.com'],
  'xunlei': ['pan.xunlei.com', 'login.xunlei.com'],
  'pan123': ['yun.123pan.cn', 'www.123pan.com', 'www.123pan.cn'],
  'guangya': ['www.guangyapan.com'],
  'aliyun': ['www.alipan.com', 'www.aliyundrive.com', 'passport.aliyundrive.com', 'passport.alipan.com'],
  'c139': ['yun.139.com', 'caiyun.139.com', 'login.10086.cn'],
  'tianyi': ['cloud.189.cn', 'open.e.189.cn'],
  'ilanzou': ['www.ilanzou.com', 'ilanzou.com'],
  'weiyun': ['www.weiyun.com', 'xui.ptlogin2.qq.com', 'open.weixin.qq.com'],
  'wopan': ['pan.wo.cn', 'panservice.mail.wo.cn'],
  'lanzou': ['pc.woozooo.com'],
  'ctfile': ['my.ctfile.com', 'www.ctfile.com'],
  'feijipan': ['www.feijipan.com', 'feijipan.com'],
  'pikpak': ['mypikpak.com', 'www.mypikpak.com']
}

export interface ScanTarget {
  action?: string
  png?: string
  box?: Bounds
  frame?: boolean
}

export function loginOrigin(platform: string, address: string): string {
  const host = /^https:\/\/([a-z0-9.-]+)(?:[/?#]|$)/.exec(address)?.[1] ?? ''
  return approved[platform]?.includes(host) ? 'https://' + host : ''
}

export function frameBox(box: Bounds, width: number, height: number): Bounds | undefined {
  if (![box.left, box.top, box.right, box.bottom].every((v: number) => Number.isFinite(v))) return undefined
  if (box.left < -0.02 || box.top < -0.02 || box.right > 1.02 || box.bottom > 1.02) return undefined
  const left = Math.max(0, Math.floor(box.left * width) - 8)
  const top = Math.max(0, Math.floor(box.top * height) - 8)
  const right = Math.min(width, Math.ceil(box.right * width) + 8)
  const bottom = Math.min(height, Math.ceil(box.bottom * height) + 8)
  return right - left >= 40 && bottom - top >= 40 ? { left, top, right, bottom } : undefined
}

export function loginQrScript(origin: string, canOpen: boolean, canScan: boolean): string {
  const provider = Object.keys(approved).find((key: string) => loginOrigin(key, origin) === origin)
  if (!provider || !origin) return "('{}')"
  const hosts = approved[provider]
  return `(() => {
  const sites = ${JSON.stringify(hosts)};
  if (window !== window.top || location.origin !== ${JSON.stringify(origin)}) return '{}';
  const clean = s => (s || '').trim().replace(/\\s+/g, ' ');
  const visible = el => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect(), s = window.getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.display !== 'none' &&
      s.visibility !== 'hidden' && Number(s.opacity) !== 0 && !el.closest('[hidden],[inert],[aria-hidden="true"]');
  };
  const attrs = e => ['aria-label','title','id','class','alt','data-testid'].map(k=>e.getAttribute(k)||'').join(' ');
  const q = /qr[-_ ]?(code|login)|scan[-_ ]?(code|login)|login[-_ ]?(scan|qr)|扫码|二维码/i;
  const sign = /login|sign[-_ ]?in|passport|登录|扫码验证|安全验证/i;
  const irrelevant = /下载(客户端|APP|应用)|扫码下载|立即下载|app下载|download[-_ ]?(app|client)|推广|付款|充值|支付|广告|[支微]付码|授权确认|公众号|关注|扫码加|扫码分享|分享码|优惠券|邀请|客服|官方社群|follow|subscribe|campaign|promo|share[-_ ]?qr|download/i;
  const walk = (doc, dx, dy) => {
    const all = selector => Array.from(doc.querySelectorAll(selector)).slice(0,300);
    const controls = all('button,a,[role=tab],[role=button],span,[title],[aria-label],[class*=switch],[class*=scan],[class*=qr],[class*=login]');
    const region = el => {
      const r=el.getBoundingClientRect(), v=window.visualViewport;
      const w=v&&v.width||window.innerWidth, h=v&&v.height||window.innerHeight;
      const x=dx+r.left-(v?v.offsetLeft:0), y=dy+r.top-(v?v.offsetTop:0);
      return {left:x/w, top:y/h, right:(x+r.width)/w, bottom:(y+r.height)/h};
    };
    const buttons = controls.filter(e=>visible(e) && !e.disabled && e.getAttribute('aria-selected')!=='true' &&
      !e.closest('form,input,[type=submit],a[href]:not([href="#"])') && !irrelevant.test(attrs(e)));
    const label = e => clean(e.getAttribute('aria-label')||e.getAttribute('title')||e.textContent);
    const click = (e,action) => { e.click(); return {action}; };
    const frameBox = [];
    for (const frame of all('iframe')) {
      if(!visible(frame) || irrelevant.test(attrs(frame))) continue;
      const src = (frame.getAttribute('src') || '').trim();
      if (!src || frame.getAttribute('srcdoc') !== null) continue;
      let target;
      try { target = new URL(src, location.origin); } catch (_) { continue; }
      if (target.protocol !== 'https:' || target.username || target.password || target.port ||
        !sites.includes(target.hostname) || irrelevant.test(target.pathname)) continue;
      const r=frame.getBoundingClientRect();
      if(r.width<96 || r.height<96) continue;
      try {
        if (frame.contentDocument && frame.contentDocument.location.origin===location.origin && doc===document) {
          const found=walk(frame.contentDocument,dx+r.left,dy+r.top);
          if(found) return found;
          continue;
        }
      } catch (_) {}
      if (sign.test(target.pathname) || sign.test(attrs(frame)) && target.origin !== location.origin ||
        /^(?:pass|passport|login|xui[.]ptlogin2)[.]/i.test(target.hostname)) {
        frameBox.push(region(frame));
      }
    }
    const selected = [];
    for (const el of all('img,canvas,svg,[style*="background-image"],[class*=qrcode],[class*=qr-code]')) {
      if(!visible(el))continue;
      const r=el.getBoundingClientRect(), size=Math.min(r.width,r.height);
      const original=Math.min(el.naturalWidth||el.width||0,el.naturalHeight||el.height||0);
      if((size<64 && (size<24 || original<96)) || Math.max(r.width,r.height)>size*1.25)continue;
      const parent=el.parentElement, legend=attrs(el)+' '+(parent?attrs(parent):'');
      const near=clean(parent && parent.textContent).slice(0,256);
      let context=el.closest('[role=dialog],form,[class*=login],[class*=passport],[id*=login],[class*=scan]');
      const source=el.tagName==='IMG'?(el.getAttribute('src')||'').split('?')[0].slice(0,190):'';
      const loginArea = context && (attrs(context)+' '+clean(context.textContent).slice(0,280));
      if (irrelevant.test(legend+' '+near+' '+source)) continue;
      const precise=q.test(legend+' '+source);
      const marked=sign.test(legend+' '+source) || /(?:扫码|二维码).{0,10}(?:登录|验证)|(?:登录|验证).{0,10}(?:扫码|二维码)/i.test(near);
      if (!marked && !(loginArea && sign.test(loginArea))) continue;
      if (!precise && !q.test(near) && !(loginArea && q.test(loginArea)) && el.tagName!=='CANVAS') continue;
      if (el.tagName==='IMG' && source && !source.startsWith('data:') && !source.startsWith('blob:')) {
        try {
          const src=new URL(el.getAttribute('src'),location.origin);
          if (src.protocol!=='https:' || src.username || src.password || src.port) continue;
        } catch (_) { continue; }
      }
      selected.push({el,score:(precise?4:0)+(context?3:0)+(el.tagName==='CANVAS'?2:el.tagName==='IMG'?1:0)});
    }
    selected.sort((a,b)=>b.score-a.score);
    const candidate=selected[0];
    if(candidate && selected.slice(1).some(other=>!(
        (other.el.contains && other.el.contains(candidate.el)) ||
        (candidate.el.contains && candidate.el.contains(other.el))))) return {};
    if(candidate && frameBox.length) return {};
    if(candidate) {
      const el=candidate.el;
      let png='';
      try {
        const w=el.naturalWidth||el.width, h=el.naturalHeight||el.height;
        if((el.tagName==='IMG'||el.tagName==='CANVAS') && w>=48 && h>=48 && w<=1536 && h<=1536) {
          const c=doc.createElement('canvas');
          c.width=w;c.height=h;
          const ctx=c.getContext('2d');
          ctx.fillStyle='#fff';ctx.fillRect(0,0,w,h);
          ctx.drawImage(el,0,0,w,h);
          const raw=c.toDataURL('image/png');
          if(raw.length<=800000)png=raw;
        }
      }catch(_){}
      const box=region(el);
      if(!png && (box.left<0 || box.top<0 || box.right>1 || box.bottom>1)) {
        el.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
        return {action:'focus'};
      }
      return {box,png};
    }
    if (${canScan}) {
      const scan=buttons.find(e=>/^(?:切换(?:到|至)?)?(?:使用)?(?:手机|微信|QQ|客户端|APP)?(?:扫码|二维码)(?:方式)?(?:登[录陆]|验证|登录账号)$|^(?:Scan to log in|Sign in with QR code)$/i.test(label(e))) ||
        buttons.find(e=>q.test(attrs(e)) && /tab|switch|toggle|mode|icon|btn/i.test(attrs(e)) &&
        (sign.test(attrs(e)) || e.closest('[class*=login],[id*=login],[class*=passport]')) && !irrelevant.test(label(e)) &&
          !/password|账号登录|密码登录|短信登录|返回|关闭/.test(label(e)) && e.getBoundingClientRect().width<100);
      if(scan) return click(scan,'scan');
    }
    if (frameBox.length===1) return {box:frameBox[0],frame:true};
    if (${canOpen} && !all('input,[role=dialog],form').some(visible)) {
      const start=buttons.find(e=>/^(登录|立即登录|去登录|登录\\s*\\/\\s*注册|登录网盘|Login|Log in|Sign in)$/i.test(label(e)) &&
        !e.closest('form,[type=submit],[class*=account],[class*=confirm]'));
      if(start) return click(start,'open');
    }
    return undefined;
  };
  return JSON.stringify(walk(document,0,0) || {});
})()`
}
