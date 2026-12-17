#!/usr/bin/env node
// 代理鉴权服务(container/proxy-auth.mts)的单元验证: 在临时 unix socket 上驱动
// 真实 HTTP, 断言"只靠代码就能钉住"的安全契约 ——
//   1. 登录页(上游字标、表单字段、CSP、no-store、中英文案、无脚本)与 /health;
//   2. /verify: 有效会话 204; 无凭据时 HTML 导航 302 /login, 其余 401;
//      任何响应都不带 WWW-Authenticate(浏览器因此不会弹原生框);
//   3. 登录: 错误口令不建会话; 正确口令 303 + cookie 属性(HttpOnly/SameSite/Path,
//      勾选"保持登录"才有 Max-Age, https 时加 Secure);
//   4. 会话: 篡改、过期、换用户名、换口令都拒绝; Basic 凭据仍可用(大小写不敏感);
//   5. 回跳只接受站内路径(开放重定向防线); 失败只加长延迟, 全局预算封顶。
//   6. 跨站 POST 不能登录/登出(Sec-Fetch-Site); 登出只清请求实际携带的会话 cookie。
// 端到端(Caddy forward_auth、dsh 登录链路)由 tests/smoke.sh 在镜像里断言。
// 用法: node tests/proxy-auth-unit.mts
import assert from 'node:assert/strict'
import { mkdtemp, rm, stat } from 'node:fs/promises'
import { createServer, request } from 'node:http'
import type { IncomingHttpHeaders } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createApp, loadOrCreateSecret, sessionKey, signSession, validateNext } from '../container/proxy-auth.mts'

const USER = 'smoke'
const PASSWORD = 'smoke-pass'
const SECRET = Buffer.alloc(32, 7)

const scratch = await mkdtemp(join(tmpdir(), 'dsh-proxy-auth-unit-'))
const socketPath = join(scratch, 'proxy-auth.sock')

/** 可控时钟: 测试需要过期会话与预算窗口。 */
let clock = 1_700_000_000_000
const now = (): number => clock

const logs: string[] = []
const server = createServer(createApp({
  user: USER,
  password: PASSWORD,
  secret: SECRET,
  now,
  // 测试里把延迟与预算都调小: 行为断言不变, 但不必真的等秒级退避。
  sourceDelay: { baseMs: 10, maxMs: 50, resetAfterMs: 60_000, maxEntries: 64 },
  globalBudget: { windowMs: 60_000, maxFails: 20 },
  log: (message) => { logs.push(message) },
}))
await new Promise<void>((resolve, reject) => {
  server.once('error', reject)
  server.listen(socketPath, () => { resolve() })
})

/** 一次请求的参数。 */
interface CallOptions {
  readonly method?: string | undefined
  readonly path?: string | undefined
  readonly headers?: Record<string, string> | undefined
  readonly body?: string | undefined
}

/** 一次响应。 */
interface CallResult {
  readonly status: number | undefined
  readonly headers: IncomingHttpHeaders
  readonly body: string
}

/**
 * 发一个请求到临时 socket。
 * @param options - `{ method, path, headers, body }`。
 * @returns `{ status, headers, body }`。
 */
function call(options: CallOptions): Promise<CallResult> {
  return new Promise((resolve, reject) => {
    const req = request({
      socketPath,
      method: options.method ?? 'GET',
      path: options.path ?? '/',
      headers: options.headers ?? {},
    }, (res) => {
      const chunks: Buffer[] = []
      res.on('data', (chunk: Buffer) => { chunks.push(chunk) })
      res.on('end', () => { resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks).toString('utf8') }) })
    })
    req.once('error', reject)
    if (options.body !== undefined) req.write(options.body)
    req.end()
  })
}

/**
 * 登录表单请求。
 * @param fields - 表单字段。
 * @returns CallOptions。
 */
function form(fields: Record<string, string>): CallOptions {
  return {
    method: 'POST',
    path: '/login',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(fields).toString(),
  }
}

/**
 * 从响应里取唯一的 Set-Cookie。
 * @param res - 响应。
 * @returns Set-Cookie 头的值。
 */
function setCookie(res: CallResult): string {
  const raw = res.headers['set-cookie']
  assert.ok(Array.isArray(raw) && raw.length === 1, 'expected exactly one Set-Cookie header')
  return raw[0] ?? ''
}

/**
 * cookie 的键值部分(不含属性)。
 * @param res - 响应。
 * @returns `name=value`。
 */
function cookiePair(res: CallResult): string {
  return setCookie(res).split(';')[0] ?? ''
}

/**
 * 响应头里的第一个值。
 * @param res - 响应。
 * @param name - 头名(小写)。
 * @returns 值或 undefined。
 */
function headerOf(res: CallResult, name: string): string | undefined {
  const raw = res.headers[name]
  const first = Array.isArray(raw) ? raw[0] : raw
  return first === undefined ? undefined : String(first)
}

try {
  // --- 纯函数: 回跳校验与密钥 -----------------------------------------------
  for (const evil of ['//evil.test', '/\\evil.test', 'http://evil.test', 'https://evil.test', '/\u0000x', '', 'x', '/'.repeat(3000)]) {
    assert.equal(validateNext(evil), '/', `next ${JSON.stringify(evil.slice(0, 20))} must fall back to /`)
  }
  for (const good of ['/', '/index.html', '/session/abc?tab=1']) {
    assert.equal(validateNext(good), good, `next ${good} must be preserved`)
  }
  const secretFile = join(scratch, 'secret')
  const first = loadOrCreateSecret(secretFile)
  assert.equal(first.length, 32)
  assert.equal((await stat(secretFile)).mode & 0o777, 0o600, 'secret file must be 0600')
  assert.equal((await stat(scratch)).mode & 0o777, 0o700, 'secret directory must be 0700')
  assert.deepEqual(loadOrCreateSecret(secretFile), first, 'an existing secret must be reused')

  // --- 登录页 ---------------------------------------------------------------
  const health = await call({ path: '/health' })
  assert.equal(health.status, 200)
  const login = await call({ path: '/login' })
  assert.equal(login.status, 200)
  assert.equal(login.headers['www-authenticate'], undefined, 'the login page must not trigger a native dialog')
  assert.equal(headerOf(login, 'cache-control'), 'no-store')
  assert.match(headerOf(login, 'content-security-policy') ?? '', /default-src 'none'/)
  assert.match(headerOf(login, 'content-security-policy') ?? '', /form-action 'self'/)
  assert.match(headerOf(login, 'content-security-policy') ?? '', /frame-ancestors 'none'/)
  for (const field of ['name="username"', 'name="password"', 'name="remember"', 'method="post"']) {
    assert.ok(login.body.includes(field), `login page is missing ${field}`)
  }
  assert.ok(login.body.includes('viewBox="0 0 182 24"'), 'the login page must carry the upstream wordmark')
  assert.ok(login.body.includes('class="badge-text"'), 'the wordmark badge text must be coloured by the stylesheet')
  assert.ok(login.body.includes('.badge-text') && login.body.includes('fill:var(--dsw-alias-label-primary-inverted)'), 'the badge text must use the upstream inverted label token')
  assert.ok(login.body.includes('--dsw-alias-button-primary-fill'), 'the login page must carry the upstream design tokens')
  assert.ok(!login.body.includes('<script'), 'the login page must not carry scripts')
  assert.ok(!login.body.includes('https://fonts.'), 'the login page must not load external resources')
  const zh = await call({ path: '/login', headers: { 'accept-language': 'zh-CN,zh;q=0.9' } })
  assert.ok(zh.body.includes('在本机保持登录'), 'the login page must follow Accept-Language')
  assert.ok(zh.body.includes('aria-hidden="true"'), 'the wordmark must stay decorative')
  const other = await call({ path: '/nope' })
  assert.equal(other.status, 404)

  // --- /verify: 未登录 ------------------------------------------------------
  const nav = await call({ path: '/verify', headers: { accept: 'text/html', 'x-forwarded-uri': '/session/abc?tab=1', 'x-forwarded-method': 'GET' } })
  assert.equal(nav.status, 302)
  assert.equal(nav.headers['location'], `/login?next=${encodeURIComponent('/session/abc?tab=1')}`)
  assert.equal(nav.headers['www-authenticate'], undefined)
  const api = await call({ path: '/verify', headers: { accept: '*/*', 'x-forwarded-uri': '/api/settings/describe', 'x-forwarded-method': 'POST' } })
  assert.equal(api.status, 401)
  assert.equal(api.headers['www-authenticate'], undefined, '401 must not carry WWW-Authenticate')
  const postNav = await call({ path: '/verify', headers: { accept: 'text/html', 'x-forwarded-method': 'POST' } })
  assert.equal(postNav.status, 401, 'only GET/HEAD navigations may be redirected to the login page')
  const evilNext = await call({ path: '/verify', headers: { accept: 'text/html', 'x-forwarded-uri': '//evil.test/x', 'x-forwarded-method': 'GET' } })
  assert.equal(evilNext.headers['location'], `/login?next=${encodeURIComponent('/x')}`, 'a protocol-relative forwarded URI must not leave this origin')

  // --- 登录: 失败 -----------------------------------------------------------
  const bad = await call(form({ username: USER, password: 'wrong' }))
  assert.equal(bad.status, 200)
  assert.equal(bad.headers['set-cookie'], undefined, 'a failed login must not set a cookie')
  assert.ok(bad.body.includes('Incorrect username or password.'), 'a failed login must explain itself')
  assert.ok(bad.body.includes('aria-invalid="true"'), 'a failed login must mark the inputs invalid')
  const badUser = await call(form({ username: 'someone-else', password: PASSWORD }))
  assert.equal(badUser.status, 200)
  assert.equal(badUser.headers['set-cookie'], undefined, 'a wrong username must not set a cookie')
  const wrongType = await call({ method: 'POST', path: '/login', headers: { 'content-type': 'application/json' }, body: '{}' })
  assert.equal(wrongType.status, 400)
  const oversize = await call(form({ username: USER, password: 'x'.repeat(8 * 1024) }))
  assert.equal(oversize.status, 413)
  const crossSiteLogin = await call({
    ...form({ username: USER, password: PASSWORD }),
    headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'cross-site' },
  })
  assert.equal(crossSiteLogin.status, 403, 'a cross-site login POST must be rejected')
  assert.equal(crossSiteLogin.headers['set-cookie'], undefined, 'a rejected cross-site login must not set a cookie')

  // --- 登录: 成功 -----------------------------------------------------------
  const remembered = await call({
    ...form({ username: USER, password: PASSWORD, remember: '1' }),
    path: '/login?next=%2Fsession%2Fabc%3Ftab%3D1',
    headers: {
      'content-type': 'application/x-www-form-urlencoded',
      'sec-fetch-site': 'same-origin',
      'x-forwarded-proto': 'https',
    },
  })
  assert.equal(remembered.status, 303)
  assert.equal(remembered.headers['location'], '/session/abc?tab=1')
  const rememberedCookie = setCookie(remembered)
  for (const attribute of ['HttpOnly', 'SameSite=Lax', 'Path=/', 'Max-Age=2592000', 'Secure']) {
    assert.ok(rememberedCookie.includes(attribute), `remembered cookie is missing ${attribute}: ${rememberedCookie}`)
  }
  const session = await call({
    ...form({ username: USER, password: PASSWORD }),
    path: '/login?next=%2F%2Fevil.test',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
  })
  assert.equal(session.status, 303)
  assert.equal(session.headers['location'], '/', 'an off-site next must fall back to /')
  const sessionCookie = setCookie(session)
  for (const attribute of ['HttpOnly', 'SameSite=Lax', 'Path=/']) {
    assert.ok(sessionCookie.includes(attribute), `session cookie is missing ${attribute}: ${sessionCookie}`)
  }
  assert.ok(!sessionCookie.includes('Max-Age'), 'an unchecked "keep me signed in" must not persist the cookie')
  assert.ok(!sessionCookie.includes('Secure'), 'plain http must not mark the cookie Secure')

  // --- /verify: 已登录 ------------------------------------------------------
  const verified = await call({ path: '/verify', headers: { cookie: cookiePair(session) } })
  assert.equal(verified.status, 204)
  const again = await call({ path: '/login', headers: { cookie: cookiePair(session) } })
  assert.equal(again.status, 303, 'a signed-in browser must skip the login page')
  const basicOk = await call({ path: '/verify', headers: { authorization: `Basic ${Buffer.from(`${USER}:${PASSWORD}`).toString('base64')}` } })
  assert.equal(basicOk.status, 204, 'curl -u must keep working')
  const basicLower = await call({ path: '/verify', headers: { authorization: `basic ${Buffer.from(`${USER}:${PASSWORD}`).toString('base64')}` } })
  assert.equal(basicLower.status, 204, 'the Basic scheme must be case-insensitive')
  const basicBad = await call({ path: '/verify', headers: { authorization: `Basic ${Buffer.from(`${USER}:nope`).toString('base64')}` } })
  assert.equal(basicBad.status, 401)

  // --- 会话: 篡改 / 过期 / 换用户名 / 换口令 --------------------------------
  const tampered = `${cookiePair(session)}x`
  const tamperedRes = await call({ path: '/verify', headers: { cookie: tampered } })
  assert.equal(tamperedRes.status, 401, 'a tampered session must be rejected')
  const key = sessionKey(SECRET, USER, PASSWORD)
  const expired = signSession(key, USER, clock - 1)
  assert.equal((await call({ path: '/verify', headers: { cookie: `dsh-proxy-session=${expired}` } })).status, 401, 'an expired session must be rejected')
  const otherUser = signSession(sessionKey(SECRET, 'someone-else', PASSWORD), 'someone-else', clock + 60_000)
  assert.equal((await call({ path: '/verify', headers: { cookie: `dsh-proxy-session=${otherUser}` } })).status, 401, 'a session for another user must be rejected')
  const otherPassword = signSession(sessionKey(SECRET, USER, 'rotated'), USER, clock + 60_000)
  assert.equal((await call({ path: '/verify', headers: { cookie: `dsh-proxy-session=${otherPassword}` } })).status, 401, 'rotating the password must revoke sessions')
  const stale = await call({ path: '/login', headers: { cookie: tampered } })
  assert.ok(setCookie(stale).includes('Max-Age=0'), 'a stale cookie must be cleared on the login page')

  // --- 登出 -----------------------------------------------------------------
  assert.equal((await call({ path: '/logout' })).status, 405, 'logout must not be a GET')
  const noCookieLogout = await call({ method: 'POST', path: '/logout' })
  assert.equal(noCookieLogout.status, 303)
  assert.equal(noCookieLogout.headers['set-cookie'], undefined, 'logout without a session cookie must not clear one')
  const crossSiteLogout = await call({
    method: 'POST',
    path: '/logout',
    headers: { cookie: cookiePair(session), 'sec-fetch-site': 'cross-site' },
  })
  assert.equal(crossSiteLogout.status, 403, 'a cross-site logout POST must be rejected')
  assert.equal(crossSiteLogout.headers['set-cookie'], undefined)
  const logout = await call({ method: 'POST', path: '/logout', headers: { cookie: cookiePair(session) } })
  assert.equal(logout.status, 303)
  assert.ok(setCookie(logout).includes('Max-Age=0'), 'logout must clear the cookie')

  // --- 限速: 连续失败只加长延迟, 绝不把知道口令的人锁在门外 -----------------
  const attacker = { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '203.0.113.7' }
  for (let attempt = 0; attempt < 5; attempt += 1) {
    const res = await call({ ...form({ username: USER, password: `guess-${String(attempt)}` }), headers: attacker })
    assert.equal(res.status, 200, 'attempts below the budget still get the form back')
  }
  const throttledAt = Date.now()
  const delayed = await call({ ...form({ username: USER, password: PASSWORD }), headers: attacker })
  assert.equal(delayed.status, 303, 'a correct password must still be accepted from a throttled source')
  assert.ok(Date.now() - throttledAt >= 40, 'a throttled source must wait before the attempt is verified')
  const otherIp = await call({ ...form({ username: USER, password: PASSWORD }), headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '198.51.100.3' } })
  assert.equal(otherIp.status, 303, 'delays must be per source, not global')
  const forwardedList = await call({
    ...form({ username: USER, password: 'wrong-from-list' }),
    headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '198.51.100.9, 203.0.113.77' },
  })
  assert.equal(forwardedList.status, 200)

  // --- 全局失败预算: 换来源也绕不过去, 窗口翻篇后恢复 -----------------------
  let exhausted = false
  for (let attempt = 0; attempt < 40 && !exhausted; attempt += 1) {
    const res = await call({
      ...form({ username: USER, password: `flood-${String(attempt)}` }),
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': `192.0.2.${String(attempt % 200)}` },
    })
    exhausted = res.status === 429
  }
  assert.ok(exhausted, 'the global failure budget must eventually reject the flood')
  const whileExhausted = await call({ ...form({ username: USER, password: PASSWORD }), headers: { 'content-type': 'application/x-www-form-urlencoded' } })
  assert.equal(whileExhausted.status, 429, 'an exhausted budget rejects even the right password until the window rolls')
  clock += 60_001
  const afterWindow = await call({ ...form({ username: USER, password: PASSWORD }), headers: { 'content-type': 'application/x-www-form-urlencoded' } })
  assert.equal(afterWindow.status, 303, 'the budget must recover after its window')

  // 日志只记来源与结果, 不记口令或 cookie。
  assert.ok(logs.some((line) => line.includes('login failed from 203.0.113.7')))
  assert.ok(logs.some((line) => line.includes('login failed from 203.0.113.77')), 'the nearest forwarded source must be used')
  assert.ok(logs.every((line) => !line.includes('198.51.100.9')), 'earlier forwarded entries must not be treated as the source')
  assert.ok(logs.every((line) => !line.includes(PASSWORD) && !line.includes('dsh-proxy-session=')), 'logs must never carry credentials')

  console.log('[proxy-auth-unit] OK: login page + sessions + Basic + next validation + throttling')
} finally {
  await new Promise<void>((resolve) => { server.close(() => { resolve() }) })
  await rm(scratch, { recursive: true, force: true })
}
