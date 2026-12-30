#!/usr/bin/env node
// 容器适配插件的单元验证(无镜像、无网络): 断言"只靠代码就能钉住"的契约 ——
//   1. launch token 文件按 0600 原子写出(Caddy 的登录重定向依赖它), token 只从
//      webserver/entry-url 事件取(0.3.0 已无 Connection.authenticatedUrl);
//   2. Config 是 Standard Schema 校验器: 默认值/覆写生效, 非法输入被拒;
//   3. 日志走 ctx.logger, 且自接的 exporter 只放行本插件自己的行
//      (本 profile 没有任何 console exporter, 少了它就等于没有日志);
//   4. settings/describe 被包裹成 hasDocument:false(settingsController 经 ctx.inject
//      延迟挂载, 不是插件激活前提);
//   5. 插件不注册任何 Web 路由(客户端资源由上游自己提供);
//   6. 客户端 half 真正执行: 注册 dsh.client/plugins.item 卡片、注入 item 图标
//      覆盖样式并渲染文案。
// 端到端效果(真实 dsh / 真实浏览器)由 tests/smoke.sh 在镜像里断言。
// 用法: node tests/plugin-unit.mjs
import assert from 'node:assert/strict'
import { mkdtemp, readdir, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { runInNewContext } from 'node:vm'

/** 收集 apply() 注册的 effect / 事件监听 / 路由处理器 / exporter, 并记录日志。 */
function createStubContext() {
  const effects = []
  const registrations = []
  const exporters = []
  const logs = []
  const listeners = []
  const injected = []
  const ctx = {
    webServer: {
      register: (route) => {
        registrations.push(route)
        return () => registrations.splice(registrations.indexOf(route), 1)
      },
    },
    settingsController: { describe: () => ({ hasDocument: true }) },
    inject: (deps, callback) => {
      injected.push(deps)
      callback(ctx)
      return () => {}
    },
    on: (event, listener) => {
      const entry = { event, listener }
      listeners.push(entry)
      return () => listeners.splice(listeners.indexOf(entry), 1)
    },
    logger: {
      info: message => logs.push(['info', message]),
      warn: message => logs.push(['warn', message]),
      error: message => logs.push(['error', message]),
      exporter: (exporter) => {
        exporters.push(exporter)
        return () => exporters.splice(exporters.indexOf(exporter), 1)
      },
    },
    effect: (callback, label) => {
      const disposer = callback()
      effects.push({ label, disposer })
      return disposer
    },
  }
  return { ctx, effects, registrations, exporters, logs, listeners, injected }
}

/** 等插件异步写出 token 文件并返回内容(写失败时保持空串)。 */
async function readTokenFile(file) {
  for (let attempt = 0; attempt < 50; attempt += 1) {
    try {
      return await readFile(file, 'utf8')
    } catch {
      await new Promise(resolve => setTimeout(resolve, 20))
    }
  }
  return ''
}

/**
 * 触发一次入口 URL 事件: entries 在 emit 返回后才被各提供者填满, 因此监听器
 * 必须延后读取(这里在调用返回后追加条目, 模拟排在插件之后的提供者)。
 * @param listener - 插件的 webserver/entry-url 监听器。
 * @param urls - 追加到 entries 的登录 URL。
 * @returns 事件协定的 entries 列表。
 */
function emitEntryUrl(listener, urls) {
  const entries = []
  listener('http://127.0.0.1:3081/', entries)
  for (const url of urls) entries.push({ label: 'dsh web', url, open: true })
  return entries
}

const scratch = await mkdtemp(join(tmpdir(), 'dsh-plugin-unit-'))

const { ctx, registrations, exporters, logs, listeners, injected } = createStubContext()
const plugin = await import('../container/plugin/index.js')
assert.equal(plugin.name, 'dsh-container-adapt', 'plugin name changed')
assert.deepEqual(plugin.inject, ['webServer'], 'plugin inject list changed')

// 客户端 half: 让插件出现在 Plugins 页的“内置插件配置”, 并保持可发现。
const packageFile = new URL('../container/plugin/package.json', import.meta.url)
const pkg = JSON.parse(await readFile(packageFile, 'utf8'))
assert.equal(pkg.dsh.client.platform, 'web', 'the client half must declare its web platform')
assert.equal(pkg.exports['./client'], './lib/client.js', 'the ./client export must point at the client bundle')
assert.equal(pkg.exports['./assets/*'], './lib/assets/*', 'the product mark assets must be exported')
for (const asset of ['container-adapt-icon-light.svg', 'container-adapt-icon-dark.svg']) {
  const svg = await readFile(new URL(`../container/plugin/lib/assets/${asset}`, import.meta.url), 'utf8')
  assert.match(svg, /^<svg /, `product mark ${asset} is missing or not an SVG`)
}
const clientSource = await readFile(new URL('../container/plugin/lib/client.js', import.meta.url), 'utf8')
assert.match(clientSource, /plugins\.item/, 'the client half must register a plugins.item card')
assert.match(clientSource, /https:\/\/github\.com\/NIyueeE\/dsh-container/, 'the card must link the project')

// 真正执行一次客户端 bundle, 而不是只 grep 字符串: 用最小 module-loader/React
// 存根跑 registration → factory → apply, 断言卡片注册与页面文案。
let clientLoaderRegistration
const injectedStyles = []
const iconDocument = {
  createElement: tag => ({ tag, dataset: {}, textContent: '', remove() {} }),
  head: { appendChild: style => injectedStyles.push(style) },
}
runInNewContext(clientSource, {
  window: { __ModuleLoader__: { load(value) { clientLoaderRegistration = value } } },
  document: iconDocument,
}, { filename: 'container/plugin/lib/client.js' })
assert.ok(clientLoaderRegistration !== undefined, 'client bundle must register through __ModuleLoader__')
assert.equal(clientLoaderRegistration.id, '@dsh-container/adapt', 'client bundle id changed')
const React = {
  createElement(type, props, ...children) {
    return { type, props, children: children.flat(Infinity) }
  },
}
const clientRequire = (id) => {
  if (id === 'react') return React
  throw new Error(`unexpected client dependency: ${id}`)
}
clientRequire.asset = reference => reference
const clientPlugin = clientLoaderRegistration.factory(clientRequire)
assert.deepEqual([...clientPlugin.inject], ['slots', 'locale'], 'client plugin inject list changed')
let clientDictionaries
let clientCardComponent
let clientRegistrationOptions
const clientContext = {
  locale: {
    bind: namespace => key => clientDictionaries?.['zh']?.[key] ?? key,
    register: (namespace, dictionaries) => {
      clientDictionaries = dictionaries
      return () => {}
    },
  },
  slots: {
    inject: (name, callback) => {
      assert.equal(name, 'plugins.item', 'client must register a plugins.item card')
      callback()
    },
    register: (options, component) => {
      clientRegistrationOptions = options
      clientCardComponent = component
      return () => {}
    },
  },
  effect: callback => callback(),
}
clientPlugin.apply(clientContext)
assert.equal(clientRegistrationOptions?.id, 'dsh-container', 'card id changed')
assert.equal(clientRegistrationOptions?.order, 50, 'card order changed')
assert.equal(clientRegistrationOptions?.label(), '容器适配', 'card label changed')
assert.equal(injectedStyles.length, 1, 'client must inject its item-icon style once')
assert.equal(injectedStyles[0].dataset.dshContainerAdapt, 'page-icons', 'icon style marker changed')
assert.match(injectedStyles[0].textContent, /container-adapt-icon-light\.svg/, 'light product mark missing')
assert.match(injectedStyles[0].textContent, /container-adapt-icon-dark\.svg/, 'dark product mark missing')
assert.match(injectedStyles[0].textContent, /data-plugin-item-detail="dsh-container"/, 'hero icon selector changed')
assert.match(injectedStyles[0].textContent, /data-plugin-item="dsh-container"/, 'sidebar icon selector changed')
assert.match(injectedStyles[0].textContent, /body\[data-ds-dark-theme\]/, 'dark theme selector missing')
assert.match(injectedStyles[0].textContent, /background-size: 36px 36px/, 'hero icon size changed')
assert.match(injectedStyles[0].textContent, /background-size: 22px 22px/, 'sidebar icon size changed')
const textOf = node => {
  if (typeof node === 'string' || typeof node === 'number') return String(node)
  if (Array.isArray(node)) return node.map(textOf).join('')
  if (node === null || typeof node !== 'object') return ''
  return textOf(node.children ?? [])
}
const nodesOf = (node, out = []) => {
  if (Array.isArray(node)) {
    for (const child of node) nodesOf(child, out)
    return out
  }
  if (node !== null && typeof node === 'object') {
    out.push(node)
    nodesOf(node.children ?? [], out)
  }
  return out
}
assert.match(
  textOf(clientCardComponent({ view: 'summary' })),
  /容器侧的登录重定向与无桌面设置页适配/,
  'card summary changed',
)
const detailNode = clientCardComponent({ view: 'page' })
const detailText = textOf(detailNode)
assert.match(detailText, /运行期钩子/, 'detail page lost the section heading')
assert.match(detailText, /Caddy 负责首次登录重定向/, 'detail page lost its explanation')
assert.match(detailText, /登录重定向/, 'detail page lost the login row')
assert.match(detailText, /设置文档/, 'detail page lost the settings row')
assert.match(detailText, /已隐藏/, 'detail page lost the settings value')
assert.match(detailText, /随 dsh-container 镜像内置/, 'detail page lost its provenance line')
assert.match(detailText, /GitHub 上的 dsh-container/, 'detail page lost the project link label')
const projectLink = nodesOf(detailNode).find(node => node.type === 'a')
assert.equal(
  projectLink?.props?.href,
  'https://github.com/NIyueeE/dsh-container',
  'detail page lost the project link',
)

// Config 走 Standard Schema(Cordis resolveConfig 直接调 '~standard'.validate)。
assert.equal(plugin.Config['~standard'].version, 1, 'Config must be a Standard Schema v1 validator')
assert.deepEqual(plugin.Config['~standard'].validate(undefined), { value: { runtimeDir: '/tmp/dsh-caddy' } })
assert.deepEqual(plugin.Config['~standard'].validate({}), { value: { runtimeDir: '/tmp/dsh-caddy' } })
assert.deepEqual(plugin.Config['~standard'].validate({ runtimeDir: '/tmp/x' }), { value: { runtimeDir: '/tmp/x' } })
assert.ok(plugin.Config['~standard'].validate({ runtimeDir: 'relative/path' }).issues, 'relative runtimeDir must be rejected')
assert.ok(plugin.Config['~standard'].validate('nope').issues, 'non-object config must be rejected')

const tokenDir = join(scratch, 'caddy')
plugin.apply(ctx, { runtimeDir: tokenDir })

// launch token 是异步写出的; 等它落盘并断言内容/权限。
const entryListeners = listeners.filter(listener => listener.event === 'webserver/entry-url')
assert.equal(entryListeners.length, 1, 'the plugin must listen for webserver/entry-url')
emitEntryUrl(entryListeners[0].listener, ['http://127.0.0.1:3081/?token=event-token'])
assert.equal(
  await readTokenFile(join(tokenDir, 'launch-token')),
  'event-token',
  'the plugin must take the launch token from the webserver/entry-url event',
)
assert.ok(
  logs.some(([, message]) => String(message).includes('webserver/entry-url')),
  'the token write must name its source in the log',
)

// 并发/重复 apply 时每个写者必须使用自己的临时文件: 固定 `.tmp` 会互相
// rename 对方的半成品。最终内容必须是某个完整 token, 且不留临时文件。
const race = createStubContext()
const raceDir = join(scratch, 'race')
plugin.apply(race.ctx, { runtimeDir: raceDir })
plugin.apply(race.ctx, { runtimeDir: raceDir })
const raceListeners = race.listeners.filter(listener => listener.event === 'webserver/entry-url')
assert.equal(raceListeners.length, 2, 'every apply must register its own entry-url listener')
emitEntryUrl(raceListeners[0].listener, ['http://127.0.0.1:3081/?token=race-1'])
emitEntryUrl(raceListeners[1].listener, ['http://127.0.0.1:3081/?token=race-2'])
let raceFiles = []
for (let attempt = 0; attempt < 100; attempt += 1) {
  await new Promise(resolve => setTimeout(resolve, 10))
  try {
    raceFiles = await readdir(raceDir)
  } catch {
    continue
  }
  if (raceFiles.includes('launch-token') && !raceFiles.some(name => name.endsWith('.tmp'))) break
}
assert.match(await readFile(join(raceDir, 'launch-token'), 'utf8'), /^race-[12]$/, 'both applies must write a complete token')
assert.deepEqual(raceFiles.filter(name => name.endsWith('.tmp')), [], 'atomic token writes must not leave temporary files')

// 上游自己提供客户端资源(webServer 的 /plugins/<包名>/assets/...), 插件不再注册路由。
assert.deepEqual(registrations, [], 'the plugin must not register Web routes')

// settings/describe 包装(遮蔽实例方法)与日志走 ctx.logger。
assert.deepEqual(injected, [['settingsController']], 'settingsController must be injected through ctx.inject')
assert.equal(ctx.settingsController.describe().hasDocument, false, 'describe must report no local document')
assert.ok(logs.some(([, message]) => String(message).includes('describe wrapped')), 'wrap must be logged through ctx.logger')
assert.ok(logs.some(([, message]) => String(message).includes('launch token written')), 'token write must be logged through ctx.logger')
assert.ok(
  logs.every(([, message]) => !String(message).startsWith('[dsh-container-adapt]')),
  'log lines must not carry a hand-written prefix (the logger owns it)',
)

// 本 profile 没有 console exporter, 插件必须自接一个且只导出自己的行 —— 否则
// docker logs / smoke 断言看不到任何插件日志。
assert.equal(exporters.length, 1, 'plugin must attach exactly one logger exporter')
const written = []
const originalWrite = process.stdout.write.bind(process.stdout)
process.stdout.write = chunk => { written.push(String(chunk)); return true }
try {
  exporters[0].export({ ts: 0, type: 'info', name: 'some-other-plugin', args: ['foreign line'] })
  exporters[0].export({ ts: 0, type: 'info', name: 'dsh-container-adapt', args: ['own line'] })
} finally {
  process.stdout.write = originalWrite
}
assert.deepEqual(
  written.map(line => line.includes('own line')),
  [true],
  'the exporter must forward this plugin\'s own lines and drop other plugins\' lines',
)

await rm(scratch, { recursive: true, force: true })
console.log('[plugin-unit] OK: launch token + Config + no Web routes + describe wrapper + client card contract')
