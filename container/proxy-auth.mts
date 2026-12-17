#!/usr/bin/env node
// dsh-container 代理鉴权服务(运行期)。职责:
//   1. 在 Caddy 前面提供账号密码登录页, 替代 basicauth 的浏览器原生对话框;
//   2. 校验通过后签发 HMAC-SHA256 会话 cookie, Caddy 用 forward_auth 逐请求验证;
//   3. 继续接受 Authorization: Basic, 让 curl 与既有脚本照常工作;
//   4. 任何失败都不发 WWW-Authenticate, 因此浏览器不会再弹原生框。
//
// 运行形态: 独立 Node 进程(unix socket, 仅 Caddy 可达), 由 dsh-web 守护。
// 它不属于 container/plugin/ 的 Cordis 插件, 不通过 --patch 挂载, 也不进 dsh
// 进程 —— 认证门必须在 dsh 之外: dsh 重启时登录页与会话不受影响, 进程挂掉时
// Caddy 对所有请求返回 502(fail-closed), 不会回退成无鉴权。
//
// 登录页按上游登录前匿名页的做法写(remote-connection 的 login-page.ts /
// anonymous/): 服务端渲染 HTML + 内联 CSS, 样式用上游 ui-theme 的 --dsw-* token
// (页面内联了用到的 token 的真实取值), 控件样式抄自 ui-primitives 的 Checkbox 与
// 登录页表单, 品牌素材来自 proxy-auth-brand.mts。不用 React: 登录前拿不到 dsh 的
// 模块加载器, 上游自己的匿名页也不用。
//
// 安全约束(与 docs/security.md 的清单一一对应):
//   - 口令用 scrypt + timingSafeEqual, 用户名与口令拼在一起比, 不做用户枚举;
//   - 会话签名密钥 = HMAC(secret, user + NUL + password), 改口令自动吊销全部会话;
//   - 持久密钥落盘在 $DSH_HOME/container-proxy-auth/secret(0600), 删除即吊销;
//   - cookie 为 HttpOnly + SameSite=Lax + Path=/, 前端是 https 时加 Secure;
//   - 口令派生并发有上限; 失败按来源 IP 逐次加长延迟(不硬锁定, 避免把同出口的
//     合法用户一起锁在门外), 并受全局失败预算约束, 防在线爆破与 CPU 耗尽;
//   - 登录后回跳只接受站内路径, 防开放重定向;
//   - 跨站 POST(Sec-Fetch-Site 非 same-origin)不能登录或登出; 登出只清浏览器
//     实际带来的会话 cookie(跨站表单被 SameSite=Lax 扣下 cookie 时清不掉会话);
//   - 页面内联 HTML/CSS/SVG, 无 JS、无外部资源, 带 CSP 与 no-store。
import { createHmac, randomBytes, scrypt, timingSafeEqual } from 'node:crypto'
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import type { IncomingHttpHeaders, IncomingMessage, ServerResponse } from 'node:http'
import { dirname, join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { BRAND_WORDMARK, CHECK_ICON } from './proxy-auth-brand.mts'

/** 会话 cookie 名; 与 dsh 自己的 dsh-auth-* 区分。 */
const COOKIE_NAME = 'dsh-proxy-session'
/** 会话格式版本, 参与 MAC 计算。 */
const SESSION_VERSION = 'v1'
/** 勾选"在本机保持登录"时的会话寿命(30 天)。 */
const REMEMBER_TTL_MS = 30 * 24 * 60 * 60 * 1000
/** 不勾选时的签名寿命(12 小时); cookie 不带 Max-Age, 关闭浏览器即失效。 */
const SESSION_TTL_MS = 12 * 60 * 60 * 1000
/** scrypt 参数(N=32768, r=8: 约 32 MiB 内存、单次约 0.1-0.2 s)。 */
const SCRYPT_PARAMS = { N: 32768, r: 8, p: 1, maxmem: 64 * 1024 * 1024 }
/** 同时进行的口令派生上限; 超出即拒绝, 不排队 —— 保住 /verify 的响应时间。 */
const MAX_DERIVATIONS = 4
/** Basic 校验成功后的内存缓存窗口(脚本每请求都带 Authorization)。 */
const BASIC_CACHE_MS = 60 * 1000
const BASIC_CACHE_MAX = 256

/** 请求体上限: 登录表单只有三个短字段。 */
const MAX_BODY_BYTES = 4 * 1024
/** 回跳地址上限。 */
const MAX_NEXT_CHARS = 2048

/** 逐来源延迟的参数。 */
export interface SourceDelayTuning {
  /** 第一次失败后的等待; 之后每次翻倍。 */
  readonly baseMs: number
  /** 等待上限。 */
  readonly maxMs: number
  /** 静默多久后清零该来源的失败记录。 */
  readonly resetAfterMs: number
  /** 内存里最多记多少个来源。 */
  readonly maxEntries: number
}

/**
 * 逐来源延迟: 第 n 次连续失败后, 该来源的下一次尝试要先等 min(base * 2^(n-1), cap)。
 * 延迟而不是锁定 —— 猜密码的人被拖慢, 知道口令的人最多等几秒, 不会被
 * 同出口的恶意流量连坐锁死(硬锁定的上限会到分钟级, 是现成的拒绝服务杠杆)。
 */
const SOURCE_DELAY: SourceDelayTuning = { baseMs: 250, maxMs: 5 * 1000, resetAfterMs: 10 * 60 * 1000, maxEntries: 4096 }

/** 全局失败预算的参数。 */
export interface GlobalBudgetTuning {
  /** 固定窗口长度。 */
  readonly windowMs: number
  /** 每个窗口允许的失败校验次数。 */
  readonly maxFails: number
}

/**
 * 全局失败预算: 每分钟最多 60 次失败校验, 之后登录一律 429 直到窗口翻篇。
 * 这是唯一能限制"换 IP 并行猜"和 CPU 占用的闸门; 代价是持续的错密洪水会让
 * 登录页短暂不可用(每窗口最多一分钟), 门前无法区分攻击者与用户。
 */
const GLOBAL_FAIL_BUDGET: GlobalBudgetTuning = { windowMs: 60 * 1000, maxFails: 60 }

/** socket 与密钥的固定位置(与 dsh-web.sh 的 RUNTIME_DIR、上游的 DSH_HOME 一致)。 */
const DEFAULT_SOCKET = '/tmp/dsh-caddy/proxy-auth.sock'
const SECRET_DIRNAME = 'container-proxy-auth'
const SECRET_FILENAME = 'secret'
/** 页面脚注的项目链接(静态常量, 不接受用户输入)。 */
const PROJECT_URL = 'https://github.com/NIyueeE/dsh-container'

/** 页面语言。 */
type Language = 'en' | 'zh'

/** 页面文案; 语言按 Accept-Language 选择, 其余逻辑不依赖文案。 */
interface Copy {
  readonly title: string
  readonly description: string
  readonly username: string
  readonly password: string
  readonly remember: string
  readonly submit: string
  readonly invalid: string
  readonly busy: string
  readonly error: string
  readonly footnote: string
  readonly project: string
}

const COPY: Readonly<Record<Language, Copy>> = {
  en: {
    title: 'Sign in',
    description: 'Enter the credentials configured for this container.',
    username: 'Username',
    password: 'Password',
    remember: 'Keep me signed in on this machine',
    submit: 'Continue',
    invalid: 'Incorrect username or password.',
    busy: 'Too many sign-in attempts in progress. Try again in a moment.',
    error: 'Sign-in failed. Try again.',
    footnote: "Served by the dsh-container image's proxy layer",
    project: 'Project',
  },
  zh: {
    title: '登录',
    description: '请输入为此容器配置的账号密码。',
    username: '用户名',
    password: '密码',
    remember: '在本机保持登录',
    submit: '继续',
    invalid: '用户名或密码错误。',
    busy: '登录请求过多，请稍后再试。',
    error: '登录失败，请重试。',
    footnote: '由 dsh-container 镜像的代理层提供',
    project: '项目地址',
  },
}

/**
 * 转义 HTML 文本与属性值; 页面不拼接任何未转义输入。
 * @param value - 原始字符串。
 * @returns 可安全放进 HTML 文本或双引号属性的字符串。
 */
function escapeHtml(value: string): string {
  return value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;')
}

/**
 * 只接受站内绝对路径的回跳地址: 单个 `/` 开头, 拒绝 `//`、反斜杠、控制字符与
 * 超长值, 其余一律回 `/`。这条校验就是开放重定向的防线。
 * @param value - 来自查询串或转发头的原始 next。
 * @returns 可安全 303 的路径, 或 `/`。
 */
export function validateNext(value: string): string {
  if (value.length === 0 || value.length > MAX_NEXT_CHARS) return '/'
  if (!value.startsWith('/') || value.startsWith('//')) return '/'
  if (value.includes('\\') || /[\u0000-\u001f\u007f]/.test(value)) return '/'
  try {
    const parsed = new URL(value, 'http://next.invalid')
    if (parsed.origin !== 'http://next.invalid' || !parsed.pathname.startsWith('/')) return '/'
  } catch {
    return '/'
  }
  return value
}

/**
 * 由持久密钥与当前凭据派生会话签名密钥; 改口令即轮换, 旧会话全部失效。
 * @param secret - 持久化的 32 字节密钥。
 * @param user - 配置的用户名。
 * @param password - 配置的口令。
 * @returns 32 字节 HMAC 密钥。
 */
export function sessionKey(secret: Buffer, user: string, password: string): Buffer {
  return createHmac('sha256', secret).update(`dsh-proxy-session-key\u0000${user}\u0000${password}`).digest()
}

/**
 * 签一个会话令牌。
 * @param key - 会话签名密钥。
 * @param user - 用户名。
 * @param exp - 过期时间(毫秒)。
 * @returns `v1.<payload>.<mac>`。
 */
export function signSession(key: Buffer, user: string, exp: number): string {
  const body = Buffer.from(JSON.stringify({ v: 1, u: user, exp, n: randomBytes(8).toString('hex') })).toString('base64url')
  const mac = createHmac('sha256', key).update(`${SESSION_VERSION}.${body}`).digest('base64url')
  return `${SESSION_VERSION}.${body}.${mac}`
}

/**
 * 校验会话令牌: 版本、MAC(常量时间)、用户名、过期时间。
 * @param key - 会话签名密钥。
 * @param value - cookie 值。
 * @param user - 当前配置的用户名。
 * @param now - 当前毫秒时间戳。
 * @returns 有效时返回 true。
 */
export function verifySession(key: Buffer, value: string, user: string, now: number): boolean {
  if (value.length > 512) return false
  const parts = value.split('.')
  const version = parts[0]
  const body = parts[1]
  const mac = parts[2]
  if (parts.length !== 3 || version !== SESSION_VERSION || body === undefined || mac === undefined) return false
  const expected = createHmac('sha256', key).update(`${version}.${body}`).digest()
  const given = Buffer.from(mac, 'base64url')
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) return false
  let payload: unknown
  try {
    payload = JSON.parse(Buffer.from(body, 'base64url').toString('utf8'))
  } catch {
    return false
  }
  if (typeof payload !== 'object' || payload === null) return false
  const { u, exp } = payload as { u?: unknown; exp?: unknown }
  if (u !== user) return false
  return typeof exp === 'number' && Number.isSafeInteger(exp) && exp > now
}

/** 逐来源延迟表。 */
interface SourceDelays {
  delayFor(ip: string): number
  fail(ip: string): void
  clear(ip: string): void
}

/**
 * 逐来源的连续失败计数; 内存有上限, 超出时淘汰最早的条目。
 * @param now - 当前毫秒时间戳。
 * @param tuning - 延迟参数。
 * @returns 延迟表。
 */
function createSourceDelays(now: () => number, tuning: SourceDelayTuning): SourceDelays {
  const entries = new Map<string, { fails: number; at: number }>()
  const evict = (): void => {
    while (entries.size > tuning.maxEntries) {
      const oldest = entries.keys().next()
      if (oldest.done === true) return
      entries.delete(oldest.value)
    }
  }
  return {
    delayFor(ip) {
      const entry = entries.get(ip)
      if (entry === undefined || now() - entry.at > tuning.resetAfterMs) return 0
      return Math.min(tuning.baseMs * 2 ** (entry.fails - 1), tuning.maxMs)
    },
    fail(ip) {
      const previous = entries.get(ip)
      const fails = previous === undefined || now() - previous.at > tuning.resetAfterMs
        ? 1
        : previous.fails + 1
      entries.set(ip, { fails, at: now() })
      evict()
    },
    clear(ip) {
      entries.delete(ip)
    },
  }
}

/** 全局失败预算。 */
interface GlobalBudget {
  exhausted(): boolean
  fail(): void
}

/**
 * 全局失败预算(固定窗口): 伪造来源 IP 也无法把口令派生 CPU 打满。
 * @param now - 当前毫秒时间戳。
 * @param tuning - 预算参数。
 * @returns 预算。
 */
function createGlobalBudget(now: () => number, tuning: GlobalBudgetTuning): GlobalBudget {
  let windowStart = now()
  let fails = 0
  const roll = (): void => {
    const at = now()
    if (at - windowStart >= tuning.windowMs) {
      windowStart = at
      fails = 0
    }
  }
  return {
    exhausted() {
      roll()
      return fails >= tuning.maxFails
    },
    fail() {
      roll()
      fails += 1
    },
  }
}

/**
 * 取请求头的第一个值。
 * @param headers - Node 请求头。
 * @param name - 头名(小写)。
 * @returns 值或 undefined。
 */
function headerValue(headers: IncomingHttpHeaders, name: string): string | undefined {
  const raw = headers[name]
  const first = Array.isArray(raw) ? raw[0] : raw
  return first === undefined ? undefined : String(first)
}

/**
 * 从请求头取来源 IP; socket 只允许 Caddy 连接, 所以这里信任它转发过来的头。
 * 当前 Caddyfile 不信任客户端传入的 X-Forwarded-For, Caddy 会用实际来源覆盖它;
 * 若将来经过可信代理链, 最后一个元素是最近一跳。限速按这里取到的来源计,
 * 是减速带而不是安全边界(攻击者本来就能换 IP)。
 * @param headers - Node 请求头。
 * @returns IP 字符串, 都没有时 `unknown`。
 */
function clientIp(headers: IncomingHttpHeaders): string {
  const forwarded = (headerValue(headers, 'x-forwarded-for') ?? '')
    .split(',')
    .map((part) => part.trim())
    .filter((part) => part !== '')
  const nearest = forwarded.length > 0 ? forwarded[forwarded.length - 1] : undefined
  if (nearest !== undefined) return nearest
  return headerValue(headers, 'x-real-ip')?.trim() ?? 'unknown'
}

/**
 * 请求是否想要 HTML(浏览器导航), 决定未登录时 302 还是 401。
 * @param headers - Node 请求头。
 * @returns 是否 HTML 导航。
 */
function wantsHtml(headers: IncomingHttpHeaders): boolean {
  return (headerValue(headers, 'accept') ?? '').includes('text/html')
}

/**
 * 是否应给 cookie 加 Secure(前端代理转发过来的 proto)。
 * @param headers - Node 请求头。
 * @returns 是否 https。
 */
function isSecure(headers: IncomingHttpHeaders): boolean {
  return (headerValue(headers, 'x-forwarded-proto') ?? '').split(',')[0]?.trim().toLowerCase() === 'https'
}

/**
 * 解析 Cookie 头中的单个 cookie。
 * @param headers - Node 请求头。
 * @param name - cookie 名。
 * @returns cookie 值或 undefined。
 */
function cookieValue(headers: IncomingHttpHeaders, name: string): string | undefined {
  const text = headerValue(headers, 'cookie')
  if (text === undefined) return undefined
  for (const part of text.split(';')) {
    const index = part.indexOf('=')
    if (index >= 0 && part.slice(0, index).trim() === name) return part.slice(index + 1).trim()
  }
  return undefined
}

/**
 * 序列化会话 cookie。
 * @param value - 令牌或空串(清除)。
 * @param maxAgeSeconds - 持久 cookie 的 Max-Age; undefined 则不持久。
 * @param secure - 是否加 Secure。
 * @returns Set-Cookie 值。
 */
function sessionCookie(value: string, maxAgeSeconds: number | undefined, secure: boolean): string {
  let text = `${COOKIE_NAME}=${value}; HttpOnly; SameSite=Lax; Path=/`
  if (maxAgeSeconds !== undefined) text += `; Max-Age=${String(maxAgeSeconds)}`
  if (secure) text += '; Secure'
  return text
}

/**
 * 异步 scrypt 派生。
 * @param value - 待派生的凭据。
 * @param salt - 进程内随机盐。
 * @param length - 输出字节数。
 * @returns 派生摘要。
 */
function scryptAsync(value: string, salt: Buffer, length: number): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    scrypt(value, salt, length, SCRYPT_PARAMS, (error, derived) => {
      if (error) reject(error)
      else resolve(derived)
    })
  })
}

/**
 * 该请求的语言。
 * @param headers - Node 请求头。
 * @returns 语言代码。
 */
function languageOf(headers: IncomingHttpHeaders): Language {
  return (headerValue(headers, 'accept-language') ?? '').toLowerCase().startsWith('zh') ? 'zh' : 'en'
}

/**
 * 错误对象是否带某个 errno 码。
 * @param error - catch 到的值。
 * @param code - errno 码。
 * @returns 是否匹配。
 */
function hasCode(error: unknown, code: string): boolean {
  return error instanceof Error && (error as NodeJS.ErrnoException).code === code
}

/**
 * 登录页的内联样式。结构照上游登录前匿名页(remote-connection/src/login-page.ts):
 * 页面背景与卡片、h1/p、表单、错误行都沿用它的规则, 颜色换成 ui-theme 的语义
 * token; `.remember` 是 ui-primitives Checkbox.module.css 的规则。
 *
 * 控件尺寸按应用内控件取, 不照抄登录页的 44px: ui-primitives 的 Button md 是
 * 36px 高、圆角 --dsw-radius-md, 输入框与它等高, 桌面用 36px; 触屏(pointer:
 * coarse)回到 44px 并把输入框字号提到 16px, 保住触控目标。主按钮全宽(与上游
 * 登录页一致), 高度取 36px —— 44px 的全宽纯黑条比卡片里任何元素都重。
 */
const PAGE_STYLE = `
:root{
  color-scheme:light dark;
  /* ui-theme/src/styles/base.css */
  --dsw-font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Hiragino Sans GB','Microsoft YaHei','Helvetica Neue',Helvetica,Arial,sans-serif;
  --dsw-radius-xs:4px;--dsw-radius-md:12px;--dsw-radius-lg:16px;
  --dsw-focus-ring-width:2px;
  /* ui-theme/src/styles/design-platform.css: 页面用到的语义 token 的真实取值(浅/深) */
  --dsw-alias-bg-layer-1:light-dark(#fff,#232324);
  --dsw-alias-border-l4:light-dark(rgba(0,0,0,.16),rgba(255,255,255,.2));
  --dsw-alias-label-primary:light-dark(#0f1115,#f9fafb);
  --dsw-alias-label-secondary:light-dark(#61666b,#cfd3d6);
  --dsw-alias-label-tertiary:light-dark(#81858c,#adb2b8);
  --dsw-alias-label-caption:light-dark(#adb2b8,#81858c);
  --dsw-alias-label-primary-foreground:light-dark(#fff,#0f1115);
  --dsw-alias-label-primary-inverted:light-dark(#fff,#353638);
  --dsw-alias-button-primary-fill:light-dark(#0f1115,#f9fafb);
  --dsw-alias-button-primary-hover:light-dark(#43454a,#ebeef2);
  --dsw-alias-state-business-primary:light-dark(#4176e6,#7aaaff);
  --dsw-alias-state-error-primary:light-dark(#ec1313,#f25a5a);
}
body{margin:0;min-height:100dvh;font-family:var(--dsw-font-family);background:light-dark(#fafafa,#171717);color:var(--dsw-alias-label-primary);-webkit-font-smoothing:antialiased;-moz-osx-font-smoothing:grayscale}
.page{display:flex;flex-direction:column;align-items:center;justify-content:center;gap:16px;box-sizing:border-box;min-height:100dvh;padding:max(24px,env(safe-area-inset-top)) max(16px,env(safe-area-inset-right)) max(24px,env(safe-area-inset-bottom)) max(16px,env(safe-area-inset-left))}
/* 宽度写成一个 min(): 100% + max-width 收窄时, 卡片高度按未收窄的宽度估算, 说明文字换行后
   内边距被吃掉, 按钮会贴住下边框; 单一 min() 宽度在收窄和未收窄两种情况下都按实际宽度排版。 */
.card{display:flex;flex-direction:column;gap:12px;box-sizing:border-box;min-width:0;width:min(360px,100%);padding:24px;border:.5px solid var(--dsw-alias-border-l4);border-radius:var(--dsw-radius-lg);background:var(--dsw-alias-bg-layer-1)}
.brand{display:flex;align-items:center;margin-bottom:4px}
.brand svg{display:block}
.brand .badge-text{fill:var(--dsw-alias-label-primary-inverted)}
h1{margin:0;font-size:20px;line-height:1.3;font-weight:500}
p{margin:0;font-size:14px;line-height:1.5;overflow-wrap:anywhere}
.description{color:var(--dsw-alias-label-secondary)}
form{display:flex;flex-direction:column;gap:12px;min-width:0}
.field{display:flex;flex-direction:column;gap:6px;min-width:0}
form h2{margin:0;font-size:14px;line-height:1.5;font-weight:500}
form label{font:inherit;color:inherit}
input,button{box-sizing:border-box;min-width:0;height:36px;padding:0 12px;font:inherit;font-size:14px;line-height:22px;border-radius:var(--dsw-radius-md)}
input{width:100%;color:inherit;background:light-dark(#fafafa,#1b1b1c);border:.5px solid var(--dsw-alias-border-l4);outline:none}
input::placeholder{color:var(--dsw-alias-label-caption);opacity:1}
input:focus{border-color:var(--dsw-alias-state-business-primary)}
input[aria-invalid='true']{border:1px solid var(--dsw-alias-state-error-primary)}
.remember{display:inline-flex;align-items:center;gap:8px;font-size:14px;line-height:20px;color:var(--dsw-alias-label-primary);cursor:pointer}
.control{position:relative;display:inline-flex;flex:none}
.remember input{appearance:none;flex:0 0 auto;width:16px;height:16px;padding:0;margin:0;border:.5px solid var(--dsw-alias-border-l4);border-radius:var(--dsw-radius-xs);background:var(--dsw-alias-bg-layer-1);cursor:inherit}
.remember input:checked{border-color:var(--dsw-alias-button-primary-fill);background:var(--dsw-alias-button-primary-fill)}
.mark{position:absolute;inset:0;margin:auto;display:flex;width:12px;height:12px;visibility:hidden;pointer-events:none;color:var(--dsw-alias-label-primary-foreground)}
.remember input:checked + .mark{visibility:visible}
.remember input:focus-visible{outline:var(--dsw-focus-ring-width) solid var(--dsw-focus-ring-color,var(--dsw-alias-state-business-primary));outline-offset:2px}
/* 强制颜色模式(Windows 高对比度)交回系统原生复选框, 自绘的对勾此时不可见, 与 ui-primitives Checkbox 一致。 */
@media(forced-colors:active){.remember input{appearance:auto}.remember input:checked + .mark{visibility:hidden}}
.error{font-size:13px;line-height:1.5;color:var(--dsw-alias-state-error-primary)}
.error:empty{display:none}
button{display:inline-flex;align-items:center;justify-content:center;width:100%;padding:0 14px;cursor:pointer;font-weight:500;color:var(--dsw-alias-label-primary-foreground);background:var(--dsw-alias-button-primary-fill);border:0}
button:disabled{cursor:wait;opacity:.6}
:focus-visible{outline-color:var(--dsw-focus-ring-color,var(--dsw-alias-state-business-primary));outline-width:var(--dsw-focus-ring-width)}
.footnote{font-size:12px;line-height:18px;color:var(--dsw-alias-label-tertiary);text-align:center}
.footnote a{color:inherit;text-underline-offset:3px}
@media(hover:hover){button:not(:disabled):hover{background:var(--dsw-alias-button-primary-hover)}}
@media(pointer:coarse){input:not([type=checkbox]){height:44px;font-size:16px;line-height:24px}button{height:44px}}
`

/** 登录页要回显的内容。 */
interface LoginView {
  /** 登录后回跳的站内路径(已校验)。 */
  readonly next: string
  /** 错误文案; 空串表示没有错误。 */
  readonly error: string
  /** 上次提交的用户名。 */
  readonly username: string
}

/**
 * 渲染登录页; 所有动态值都经过转义。
 * @param t - 文案对象。
 * @param lang - 页面语言。
 * @param view - 回跳地址、错误与用户名。
 * @returns 完整 HTML 文档。
 */
function renderLogin(t: Copy, lang: Language, view: LoginView): string {
  const action = `/login?next=${encodeURIComponent(view.next)}`
  const invalid = view.error === '' ? '' : ' aria-invalid="true"'
  return `<!doctype html>
<html lang="${lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<meta name="robots" content="noindex">
<title>${escapeHtml(t.title)} · DeepSeek Harness</title>
<style>${PAGE_STYLE}</style>
</head>
<body>
<main class="page">
<section id="auth-card" class="card" aria-labelledby="title">
<div class="brand">${BRAND_WORDMARK}</div>
<h1 id="title">${escapeHtml(t.title)}</h1>
<p class="description">${escapeHtml(t.description)}</p>
<form method="post" action="${escapeHtml(action)}">
<div class="field">
<h2><label for="username">${escapeHtml(t.username)}</label></h2>
<input id="username" name="username" type="text" autocomplete="username" autocapitalize="off" autocorrect="off" spellcheck="false" required autofocus value="${escapeHtml(view.username)}" aria-describedby="form-error"${invalid}>
</div>
<div class="field">
<h2><label for="password">${escapeHtml(t.password)}</label></h2>
<input id="password" name="password" type="password" autocomplete="current-password" required aria-describedby="form-error"${invalid}>
</div>
<label class="remember"><span class="control"><input type="checkbox" name="remember" value="1"><span class="mark" aria-hidden="true">${CHECK_ICON}</span></span><span>${escapeHtml(t.remember)}</span></label>
<p id="form-error" class="error" role="alert">${escapeHtml(view.error)}</p>
<button type="submit">${escapeHtml(t.submit)}</button>
</form>
</section>
<p class="footnote">${escapeHtml(t.footnote)} · <a href="${PROJECT_URL}" target="_blank" rel="noreferrer noopener">${escapeHtml(t.project)}</a></p>
</main>
</body>
</html>
`
}

/**
 * 读取请求体; 超过上限返回 undefined(调用方拒绝并关闭连接)。
 * @param req - Node 请求。
 * @returns body 文本或 undefined。
 */
async function readBody(req: IncomingMessage): Promise<string | undefined> {
  const chunks: Buffer[] = []
  let total = 0
  for await (const raw of req) {
    const chunk = raw as Buffer
    total += chunk.byteLength
    if (total > MAX_BODY_BYTES) return undefined
    chunks.push(chunk)
  }
  return Buffer.concat(chunks).toString('utf8')
}

/** createApp 的参数。 */
export interface AppOptions {
  /** 配置的用户名。 */
  readonly user: string
  /** 配置的口令。 */
  readonly password: string
  /** 持久化的会话密钥。 */
  readonly secret: Buffer
  /** 当前时间(毫秒); 测试注入可控时钟。 */
  readonly now?: (() => number) | undefined
  /** 逐来源延迟参数; 测试调小。 */
  readonly sourceDelay?: SourceDelayTuning | undefined
  /** 全局失败预算; 测试调小。 */
  readonly globalBudget?: GlobalBudgetTuning | undefined
  /** 日志出口(只记来源与结果, 不记凭据)。 */
  readonly log?: ((message: string) => void) | undefined
}

/**
 * 构造请求处理器; 与 main() 分离是为了让单测在临时 socket 上驱动真实 HTTP。
 * @param options - 凭据、密钥与限速参数。
 * @returns `(req, res) => Promise<void>`。
 */
export function createApp(options: AppOptions): (req: IncomingMessage, res: ServerResponse) => Promise<void> {
  const { user, password } = options
  const now = options.now ?? Date.now
  const log = options.log ?? ((): void => {})
  const salt = randomBytes(16)
  // 正确凭据的摘要只算一次; 每个请求只对候选值做一次派生再常量时间比较。
  const digestPromise = scryptAsync(`${user}\u0000${password}`, salt, 32)
  const key = sessionKey(options.secret, user, password)
  const delays = createSourceDelays(now, options.sourceDelay ?? SOURCE_DELAY)
  const budget = createGlobalBudget(now, options.globalBudget ?? GLOBAL_FAIL_BUDGET)
  const basicCacheKey = randomBytes(32)
  const basicCache = new Map<string, number>()
  let inFlight = 0

  /**
   * 派生一个候选口令摘要; 并发已满时返回 undefined(调用方 fail closed)。
   * @param value - `user + NUL + password`。
   * @returns 候选摘要或 undefined。
   */
  const derive = async (value: string): Promise<Buffer | undefined> => {
    if (inFlight >= MAX_DERIVATIONS) return undefined
    inFlight += 1
    try {
      return await scryptAsync(value, salt, 32)
    } finally {
      inFlight -= 1
    }
  }

  /**
   * 候选摘要是否等于正确凭据的摘要(常量时间比较)。
   * @param candidate - derive() 的结果, undefined 表示并发已满。
   * @param expected - 正确凭据的摘要。
   * @returns 是否匹配。
   */
  const matches = (candidate: Buffer | undefined, expected: Buffer): boolean => candidate !== undefined
    && candidate.length === expected.length
    && timingSafeEqual(candidate, expected)

  const securityHeaders: Readonly<Record<string, string>> = {
    'cache-control': 'no-store',
    'referrer-policy': 'no-referrer',
    'x-content-type-options': 'nosniff',
  }
  const htmlHeaders: Readonly<Record<string, string>> = {
    ...securityHeaders,
    'content-type': 'text/html; charset=utf-8',
    'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
    'x-frame-options': 'DENY',
  }

  /**
   * 请求 URL 上的 next(已校验)。
   * @param req - Node 请求。
   * @returns 站内路径。
   */
  const nextOf = (req: IncomingMessage): string => validateNext(new URL(req.url ?? '/', 'http://proxy.invalid').searchParams.get('next') ?? '/')

  /**
   * 请求是否带有效会话。
   * @param req - Node 请求。
   * @returns 是否已登录。
   */
  const signedIn = (req: IncomingMessage): boolean => {
    const cookie = cookieValue(req.headers, COOKIE_NAME)
    return cookie !== undefined && verifySession(key, cookie, user, now())
  }

  /**
   * 回登录页。
   * @param req - Node 请求。
   * @param res - Node 响应。
   * @param status - 状态码。
   * @param error - 错误文案。
   * @param username - 回显的用户名。
   * @param extra - 额外响应头。
   */
  const loginResponse = (req: IncomingMessage, res: ServerResponse, status: number, error: string, username: string, extra: Readonly<Record<string, string>> = {}): void => {
    const lang = languageOf(req.headers)
    const html = renderLogin(COPY[lang], lang, { next: nextOf(req), error, username })
    res.writeHead(status, { ...htmlHeaders, ...extra })
    res.end(req.method === 'HEAD' ? undefined : html)
  }

  /**
   * 重定向。
   * @param res - Node 响应。
   * @param location - 站内路径。
   * @param extra - 额外响应头。
   */
  const redirect = (res: ServerResponse, location: string, extra: Readonly<Record<string, string>> = {}): void => {
    res.writeHead(303, { ...securityHeaders, location, ...extra })
    res.end()
  }

  /**
   * 401(不带 WWW-Authenticate, 浏览器因此不会弹原生框)。
   * @param res - Node 响应。
   */
  const unauthorized = (res: ServerResponse): void => {
    res.writeHead(401, { ...securityHeaders, 'content-type': 'text/plain; charset=utf-8' })
    res.end('unauthorized\n')
  }

  /**
   * 403: 拒绝跨站状态变更(浏览器表单带 Sec-Fetch-Site; script/curl 不带)。
   * @param res - Node 响应。
   */
  const forbidden = (res: ServerResponse): void => {
    res.writeHead(403, { ...securityHeaders, 'content-type': 'text/plain; charset=utf-8' })
    res.end('forbidden\n')
  }

  /**
   * 状态变更 POST 是否来自同源页面(或非浏览器客户端)。
   * 登录页表单是 form-action 'self', 浏览器提交时 Sec-Fetch-Site 为 same-origin;
   * 缺失该头(旧浏览器、curl、脚本)时按无浏览器 CSRF 上下文放行。
   * @param headers - Node 请求头。
   * @returns 是否允许。
   */
  const sameOriginOrNoBrowser = (headers: IncomingHttpHeaders): boolean => {
    const site = headerValue(headers, 'sec-fetch-site')?.trim().toLowerCase()
    return site === undefined || site === '' || site === 'same-origin'
  }

  const handleLoginGet = (req: IncomingMessage, res: ServerResponse): void => {
    if (signedIn(req)) {
      redirect(res, nextOf(req))
      return
    }
    // 带着无效/过期 cookie 回来时顺手清掉, 避免浏览器反复带一个没用的值。
    const stale = cookieValue(req.headers, COOKIE_NAME) !== undefined
      ? { 'set-cookie': sessionCookie('', 0, isSecure(req.headers)) }
      : {}
    loginResponse(req, res, 200, '', '', stale)
  }

  const handleLoginPost = async (req: IncomingMessage, res: ServerResponse): Promise<void> => {
    const t = COPY[languageOf(req.headers)]
    const next = nextOf(req)
    if (signedIn(req)) {
      redirect(res, next)
      return
    }
    if (!(headerValue(req.headers, 'content-type') ?? '').toLowerCase().startsWith('application/x-www-form-urlencoded')) {
      loginResponse(req, res, 400, t.error, '')
      return
    }
    const ip = clientIp(req.headers)
    if (budget.exhausted()) {
      log(`login rejected (budget) from ${ip}`)
      loginResponse(req, res, 429, t.busy, '')
      return
    }
    const wait = delays.delayFor(ip)
    if (wait > 0) await new Promise((resolve) => { setTimeout(resolve, wait) })
    const body = await readBody(req)
    if (body === undefined) {
      res.writeHead(413, { ...securityHeaders, connection: 'close' })
      res.end()
      req.destroy()
      return
    }
    const form = new URLSearchParams(body)
    const username = form.get('username') ?? ''
    const [expected, candidate] = await Promise.all([
      digestPromise,
      derive(`${username}\u0000${form.get('password') ?? ''}`),
    ])
    if (candidate === undefined) {
      log(`login rejected (busy) from ${ip}`)
      loginResponse(req, res, 429, t.busy, username)
      return
    }
    if (!matches(candidate, expected)) {
      delays.fail(ip)
      budget.fail()
      log(`login failed from ${ip}`)
      loginResponse(req, res, 200, t.invalid, username)
      return
    }
    delays.clear(ip)
    const remember = form.get('remember') === '1'
    const token = signSession(key, user, now() + (remember ? REMEMBER_TTL_MS : SESSION_TTL_MS))
    log(`login ok from ${ip}${remember ? ' (remembered)' : ''}`)
    redirect(res, next, {
      'set-cookie': sessionCookie(token, remember ? Math.floor(REMEMBER_TTL_MS / 1000) : undefined, isSecure(req.headers)),
    })
  }

  const handleVerify = async (req: IncomingMessage, res: ServerResponse): Promise<void> => {
    if (signedIn(req)) {
      res.writeHead(204, securityHeaders)
      res.end()
      return
    }
    const authorization = headerValue(req.headers, 'authorization')
    const basic = authorization === undefined ? null : /^basic[ \t]+(.+)$/i.exec(authorization.trim())
    if (basic !== null) {
      const decoded = Buffer.from((basic[1] ?? '').trim(), 'base64').toString('utf8')
      const separator = decoded.indexOf(':')
      if (separator < 0) {
        unauthorized(res)
        return
      }
      // 与表单登录用同一个拼接形式(user + NUL + password), 共用一份摘要。
      const credential = `${decoded.slice(0, separator)}\u0000${decoded.slice(separator + 1)}`
      const cacheId = createHmac('sha256', basicCacheKey).update(credential).digest('hex')
      const cachedUntil = basicCache.get(cacheId)
      if (cachedUntil !== undefined && cachedUntil > now()) {
        res.writeHead(204, securityHeaders)
        res.end()
        return
      }
      if (budget.exhausted()) {
        unauthorized(res)
        return
      }
      const [expected, candidate] = await Promise.all([digestPromise, derive(credential)])
      if (matches(candidate, expected)) {
        if (basicCache.size >= BASIC_CACHE_MAX) {
          const oldest = basicCache.keys().next()
          if (oldest.done === false) basicCache.delete(oldest.value)
        }
        basicCache.set(cacheId, now() + BASIC_CACHE_MS)
        res.writeHead(204, securityHeaders)
        res.end()
        return
      }
      budget.fail()
      log(`basic auth failed from ${clientIp(req.headers)}`)
    }
    const method = headerValue(req.headers, 'x-forwarded-method')
    if (wantsHtml(req.headers) && (method === undefined || method === 'GET' || method === 'HEAD')) {
      const original = new URL(headerValue(req.headers, 'x-forwarded-uri') ?? '/', 'http://proxy.invalid')
      const target = validateNext(`${original.pathname}${original.search}`)
      res.writeHead(302, { ...securityHeaders, location: `/login?next=${encodeURIComponent(target)}` })
      res.end()
      return
    }
    unauthorized(res)
  }

  return async (req, res) => {
    try {
      const url = new URL(req.url ?? '/', 'http://proxy.invalid')
      if (url.pathname === '/health') {
        res.writeHead(200, { ...securityHeaders, 'content-type': 'text/plain; charset=utf-8' })
        res.end(req.method === 'HEAD' ? undefined : 'ok\n')
        return
      }
      if (url.pathname === '/login') {
        if (req.method === 'GET' || req.method === 'HEAD') {
          handleLoginGet(req, res)
          return
        }
        if (req.method === 'POST') {
          if (!sameOriginOrNoBrowser(req.headers)) {
            forbidden(res)
            return
          }
          await handleLoginPost(req, res)
          return
        }
        res.writeHead(405, { ...securityHeaders, allow: 'GET, HEAD, POST' })
        res.end()
        return
      }
      if (url.pathname === '/verify') {
        await handleVerify(req, res)
        return
      }
      if (url.pathname === '/logout') {
        // 只接受 POST: GET 的登出会被跨站图片/链接触发, 属于不必要的骚扰面。
        if (req.method !== 'POST') {
          res.writeHead(405, { ...securityHeaders, allow: 'POST' })
          res.end()
          return
        }
        if (!sameOriginOrNoBrowser(req.headers)) {
          forbidden(res)
          return
        }
        // 只清浏览器实际带来的会话 cookie: 跨站 POST 被 SameSite=Lax 扣下 cookie 时
        // 这里没有可清的东西, 不能替别人的会话落 Set-Cookie。
        const clear = cookieValue(req.headers, COOKIE_NAME) === undefined
          ? {}
          : { 'set-cookie': sessionCookie('', 0, isSecure(req.headers)) }
        redirect(res, '/login', clear)
        return
      }
      res.writeHead(404, securityHeaders)
      res.end()
    } catch (error) {
      log(`request failed: ${error instanceof Error ? error.message : String(error)}`)
      if (!res.headersSent) {
        res.writeHead(500, securityHeaders)
        res.end()
      } else {
        res.end()
      }
    }
  }
}

/**
 * 读取或创建持久会话密钥; 目录 0700、文件 0600。
 * @param file - 绝对路径。
 * @returns 32 字节密钥 Buffer。
 */
export function loadOrCreateSecret(file: string): Buffer {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 })
  const read = (): Buffer => {
    const secret = Buffer.from(readFileSync(file, 'utf8').trim(), 'hex')
    if (secret.length !== 32) throw new Error(`${file}: expected 32 bytes of hex`)
    chmodSync(file, 0o600)
    return secret
  }
  if (existsSync(file)) return read()
  const secret = randomBytes(32)
  try {
    writeFileSync(file, `${secret.toString('hex')}\n`, { mode: 0o600, flag: 'wx' })
    return secret
  } catch (error) {
    // 另一个进程刚好先创建了: 读它, 而不是失败退出。
    if (!hasCode(error, 'EEXIST')) throw error
    return read()
  }
}

/**
 * 进程入口: 校验环境、监听 unix socket、处理退出清理。
 */
function main(): void {
  const user = process.env['DSH_PROXY_USER'] ?? ''
  const password = process.env['DSH_PROXY_PASSWORD'] ?? ''
  if (user === '' || password === '') {
    console.error('[proxy-auth] DSH_PROXY_USER and DSH_PROXY_PASSWORD must both be set')
    process.exit(1)
  }
  const home = process.env['HOME'] ?? ''
  if (home === '') {
    console.error('[proxy-auth] HOME is not set')
    process.exit(1)
  }
  const dshHome = process.env['DSH_HOME'] ?? join(home, '.dsh')
  let secret: Buffer
  try {
    secret = loadOrCreateSecret(join(dshHome, SECRET_DIRNAME, SECRET_FILENAME))
  } catch (error) {
    console.error(`[proxy-auth] cannot use the session secret: ${error instanceof Error ? error.message : String(error)}`)
    process.exit(1)
  }
  const socketPath = process.argv[2] ?? DEFAULT_SOCKET
  mkdirSync(dirname(socketPath), { recursive: true, mode: 0o700 })
  rmSync(socketPath, { force: true })
  const server = createServer(createApp({
    user,
    password,
    secret,
    log: (message) => { console.error(`[proxy-auth] ${message}`) },
  }))
  server.requestTimeout = 10_000
  server.headersTimeout = 5_000
  server.maxHeadersCount = 100
  let closing = false
  const shutdown = (): void => {
    if (closing) return
    closing = true
    const done = (): void => {
      rmSync(socketPath, { force: true })
      process.exit(0)
    }
    setTimeout(done, 2000).unref()
    server.close(done)
  }
  process.on('SIGTERM', shutdown)
  process.on('SIGINT', shutdown)
  server.on('error', (error) => {
    console.error(`[proxy-auth] ${error.message}`)
    process.exit(1)
  })
  server.listen(socketPath, () => {
    chmodSync(socketPath, 0o600)
    console.error(`[proxy-auth] listening on ${socketPath}`)
  })
}

const invokedDirectly = process.argv[1] !== undefined
  && pathToFileURL(process.argv[1]).href === import.meta.url
if (invokedDirectly) main()
