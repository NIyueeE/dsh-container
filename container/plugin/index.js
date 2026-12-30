// dsh-container 容器适配插件(运行期)。职责:
//   1. 把 dsh 进程的 launch token 写到 /tmp/dsh-caddy/launch-token, 供 Caddy 在
//      浏览器首次访问 / 时 302 到 /?token=...; 浏览器随后从 dsh 拿到
//      HttpOnly/SameSite=Strict 会话 cookie 并自己持有 —— 容器不再注入 cookie,
//      也不改写 Host/Origin;
//   2. 隐藏"打开配置文件"按钮: 容器无桌面, 上游 openSettingsDocument 无
//      headless 兜底(会 spawn 原生文本编辑器命令扑空)—— 让 settings/describe
//      报告 hasDocument:false, 浏览器侧 SettingsDocumentAction 按上游自身逻辑
//      (status !== 'ready' → 不渲染)让按钮整个消失, 不引入任何浏览器侧代码。
//
// 构建期没有后处理: 上游自己压缩客户端产物, 并把客户端图片 emit 成真实文件
// (由 /plugins/<包名>/assets/<内容哈希> 提供), 所以这里只剩进程内适配。
//
// 遵循上游插件规范: 导出 name/inject/apply/Config; 所有服务依赖都经 Cordis 注入
// (静态 inject 或 ctx.inject, 后者让 token 写入不因设置服务缺席而停摆);
// 日志走 ctx.logger; 实例级可变参数是 Config 字段(从 overlay 条目的 config
// 传入), 不读环境变量。
//
// 上游核对:
//   - 带进程 launch token 的登录 URL: 0.2.3 起由 host-authentication-token 插件
//     作为 `dsh web` 条目推进 `webserver/entry-url` 事件; 0.2.2 及更早的
//     Connection.authenticatedUrl() 已在 0.3.0 移除, 镜像也不再保留那条回退
//     (版本策略只保证上游最新 tag)。插件自己不生成凭证, token 只用于首次
//     浏览器登录, 不在插件内交换 cookie;
//   - dsh 的浏览器会话 cookie 由 Connection 在 index token 交换时 Set-Cookie,
//     天然带 HttpOnly/SameSite=Strict, 并绑定浏览器实际使用的 authority;
//   - dsh 的 Host/Origin 围栏原样生效: 外部 authority 由 dsh-web 的
//     --trusted-host 授权, Caddy 只转发, 不改写;
//   - settings-controller 的 describe() 硬编码 hasDocument: true —— 没有
//     provider 侧属性可翻, 只能包 settingsController 实例的 describe。
//     Gateway 调远程方法是 invoke 期在实例上动态取值后再 Reflect.apply 带上
//     receiver(packages/api/gateway/src/index.ts), 实例自有属性即遮蔽原型
//     方法;
//   - 按钮渲染门: SettingsDocumentAction 仅在 store 由 describe 镜像推导出
//     status==='ready'(即 hasDocument:true)时渲染。
//
// 幂等与稳健性:
// - 每次 dsh web 启动(含崩溃重启、dsh-restart)都会重新写一次 token;
// - token 文件是状态而非事件: 内容 = 当前进程的 launch token; 原子写
//   (tmp + rename), dsh-web 的 cat 永远读不到半截文件;
// - 写文件带短重试, 瞬时失败不会让 dsh-web 空等 120s 后 fail-fast;
// - 自举最终失败只记录日志、不阻止 dsh web 启动: 文件缺失时 dsh-web 会在有界
//   等待后 fail-fast; 文件已存在时监督器继续用现有内容服务(不因一次写失败
//   杀掉容器, 避免重启策略下的崩溃循环)。浏览器仍可直接打开 dsh 打印的
//   token URL 登录, 不依赖这个重定向。
import { randomUUID } from 'node:crypto'
import { mkdir, rename, rm, writeFile } from 'node:fs/promises'
import { dirname, join } from 'node:path'

export const name = 'dsh-container-adapt'
// webServer 是 token 事件的来源, 也把插件限制在有 Web 服务的 profile;
// settingsController 是第 2 项职责的落点, 但不是激活前提 —— token 写入是登录
// 链路的关键路径, 由 ctx.inject 在服务就绪时单独挂载, 不与第 2 项职责同生共死。
export const inject = ['webServer']

/**
 * launch token 状态文件所在目录: 默认值与 `container/dsh-web.sh` 的 `RUNTIME_DIR`
 * 共享(监督器从同一路径读取)。它是**实例级**参数而非部署配置 —— 需要跑隔离实例
 * (本机验证第二个 dsh web)时, 在 overlay 条目的 `config:` 里覆写, 而不是靠环境
 * 变量: 上游规则明确"a `DEFAULT_*` constant or test hook is not configurability",
 * 可变的实例参数应当是可校验的 `Config` 字段。
 * 注意: 覆写它必须同时改 `dsh-web.sh` 的 `RUNTIME_DIR`, 否则监督器等不到 token
 * 文件会在有界等待后 fail-fast(这也是正式部署不传 config 的原因)。
 */
const DEFAULT_RUNTIME_DIR = '/tmp/dsh-caddy'
const TOKEN_FILENAME = 'launch-token'

/** launch token 只允许 Caddyfile 安全的 URL-safe 字符; 上游 token 是 base64url。 */
const TOKEN_PATTERN = /^[A-Za-z0-9_-]+$/
/** 上游登录 URL 里 token 的参数名。 */
const TOKEN_QUERY = 'token'

/**
 * 插件配置。Cordis 用 Standard Schema 校验(`resolveConfig()` 调
 * `Config['~standard'].validate(config)`), 因此这里手写校验器即可, 插件不必
 * 引入 schemastery 依赖(它只被 `--patch` 按绝对路径加载, 没有自己的 node_modules)。
 */
export const Config = {
  '~standard': {
    version: 1,
    vendor: 'dsh-container',
    /**
     * 校验并补默认值。
     * @param value - overlay 条目 `config:` 里的原始值(缺省时是 undefined)。
     * @returns 校验后的配置, 或 Standard Schema 的 issues 列表。
     */
    validate(value) {
      if (value !== undefined && (typeof value !== 'object' || value === null || Array.isArray(value))) {
        return { issues: [{ message: 'dsh-container-adapt config must be an object' }] }
      }
      const runtimeDir = value?.runtimeDir ?? DEFAULT_RUNTIME_DIR
      if (typeof runtimeDir !== 'string' || !runtimeDir.startsWith('/')) {
        return { issues: [{ message: 'runtimeDir must be an absolute path' }] }
      }
      return { value: { runtimeDir } }
    },
  },
}

/** 写盘的重试次数与间隔: 只覆盖写盘瞬时失败; token 在事件处理时一次提取。 */
const WRITE_RETRIES = 5
const WRITE_RETRY_DELAY_MS = 500

/**
 * 原子写入: 先写同目录唯一临时文件再 rename, 读方永远拿到完整内容或旧内容。
 * 临时名必须唯一: 同一进程内重复 apply/并发写同一个 token 文件时, 固定
 * `.tmp` 会让两个写者互相 rename 对方的半成品。无论成功失败都清理临时文件。
 */
async function writeFileAtomically(file, content) {
  await mkdir(dirname(file), { recursive: true, mode: 0o700 })
  const tmpFile = `${file}.${process.pid}.${randomUUID()}.tmp`
  try {
    await writeFile(tmpFile, content, { mode: 0o600, flag: 'wx' })
    await rename(tmpFile, file)
  } finally {
    await rm(tmpFile, { force: true })
  }
}

/**
 * 上游 0.2.3 起: host-authentication-token 把登录 URL 作为 `dsh web` 条目推进
 * webserver/entry-url 的 entries。entries 在 emit 期间由各监听器按注册顺序同步
 * 追加, 本插件可能排在提供者之前, 因此调用方必须等 emit 返回(下一个微任务)再读。
 * 只接受带一个 URL-safe token 参数的条目; 其它插件推进的入口 URL 一律跳过。
 * @param entries - 事件携带的入口 URL 列表(可能为空)。
 * @returns 找到的 launch token, 或 undefined。
 */
function tokenFromEntryUrls(entries) {
  for (const entry of entries) {
    if (typeof entry?.url !== 'string') continue
    let url
    try {
      url = new URL(entry.url)
    } catch {
      continue
    }
    const token = url.searchParams.get(TOKEN_QUERY)
    if (token !== null && TOKEN_PATTERN.test(token)) return token
  }
  return undefined
}

/**
 * 把已提取的 launch token 原子写入状态文件。只重试写盘: 入口事件触发时
 * entries 已经完整(见 tokenFromEntryUrls), 提取失败再等也不会变, 由后续事件
 * 或 dsh-web 的有界等待处理。
 * @param ctx - 插件上下文(日志走 ctx.logger)。
 * @param tokenFile - launch token 状态文件路径。
 * @param token - 从入口 URL 提取的 launch token。
 * @param source - 取 token 的上游来源, 只用于日志。
 * @returns 是否已成功写入。
 */
async function writeLaunchToken(ctx, tokenFile, token, source) {
  let lastError
  for (let attempt = 1; attempt <= WRITE_RETRIES; attempt += 1) {
    try {
      await writeFileAtomically(tokenFile, token)
      ctx.logger.info(`launch token written for the proxy login redirect (${source})`)
      return true
    } catch (error) {
      lastError = error
      if (attempt < WRITE_RETRIES) {
        await new Promise((resolve) => { setTimeout(resolve, WRITE_RETRY_DELAY_MS) })
      }
    }
  }
  const message = lastError instanceof Error ? lastError.message : String(lastError)
  ctx.logger.error(`launch token write failed: ${message}`)
  return false
}

/** describe 包装标记: 保证多次 apply(dsh web 每次启动/重启)幂等。 */
const DESCRIBE_WRAPPED = Symbol.for('dsh-container-adapt.describeWrapped')

/**
 * 日志可见性: 本镜像的 web profile 没有挂载 console exporter(vendored 的
 * `@deepseek-ai/cordis-plugin-logger-console` 没有出现在任何 bundle 里), 因此
 * `ctx.logger` 默认**什么都不输出**。而本镜像的运维面依赖这些行: dsh-web 把 dsh 的
 * stdout 镜像进容器日志、smoke 断言据此判断 token 写入成功、docs 的排障步骤也指向它。
 * 这里用上游标准 API `ctx.logger.exporter()`(AppBoot 也这么接诊断 exporter)注册一个
 * **只导出本插件日志**的 exporter —— 按 `message.name` 过滤, 不改动其它插件的输出;
 * 调用点仍然全部走 `ctx.logger`。
 * @param ctx - 插件上下文(其 logger 暴露 exporter 注册, disposer 随 fiber 自动撤销)。
 */
function exportOwnLogs(ctx) {
  ctx.logger.exporter({
    export: (message) => {
      if (message.name !== name) return
      const detail = message.args
        .map((arg) => (arg instanceof Error ? arg.message : typeof arg === 'string' ? arg : JSON.stringify(arg)))
        .join(' ')
      process.stdout.write(`${new Date(message.ts).toISOString()} [${String(message.type)}] ${message.name}: ${detail}\n`)
    },
  })
}

/**
 * 强制 settings/describe 报告 hasDocument:false —— 上游把它写死成 true,
 * provider 侧没有可翻的属性。
 *
 * 为什么是"遮蔽实例方法"这种写法: Cordis 没有"只改一个方法返回值"的标准入口 ——
 * `ctx.intercept(name, config)` 只合并**服务配置**(不碰实现), `reflect.set(name,
 * value)` 明确要求"调用方自己的 fiber 提供过该服务"(源码: `impl.fiber !==
 * this.ctx.fiber` → throw "cannot set property ... in multiple fibers"), 而
 * settingsController 由上游插件提供; 客户端渲染门也只读 describe 的
 * `hasDocument`(SettingsDocumentAction: `status !== 'ready'` → 不渲染), 没有可注入
 * 的客户端能力位。因此最小可行的偏离就是遮蔽这一个方法 —— 它成立是因为 Gateway
 * 在 invoke 期动态取值再 `Reflect.apply`(见 packages/api/gateway/src/index.ts),
 * 而不是靠实例属性缓存。上游一旦给出配置开关/headless 兜底, 这里就删掉
 * (docs/upstream-contract.md § Simplification triggers)。
 *
 * @param controller - settingsController 服务实例(经 ctx.inject 在服务就绪时传入;
 *    缺失时静默跳过, 不阻塞插件其余职责)。
 * @param logger - 插件 ctx 的 logger。
 */
function forceNoSettingsDocument(controller, logger) {
  if (controller === undefined) return
  const original = controller.describe
  if (typeof original !== 'function' || original[DESCRIBE_WRAPPED]) return
  const wrapped = function describeWithoutDocument() {
    return { ...original.apply(this, arguments), hasDocument: false }
  }
  Object.defineProperty(wrapped, DESCRIBE_WRAPPED, { value: true })
  Object.defineProperty(controller, 'describe', { value: wrapped, configurable: true })
  logger.info('settings describe wrapped: hasDocument forced to false')
}

/** 挂载: token 写入不阻塞插件激活(失败由 dsh-web 的等待超时兜底)。 */
export function apply(ctx, config) {
  // 0) 日志可见性: 本 profile 无 console exporter, 自接一个(只导出本插件日志)。
  exportOwnLogs(ctx)

  // 1) 把 launch token 交给 Caddy 的登录重定向。URL 从 webserver/entry-url
  //    事件来(可能晚于插件激活); 取到一次即不再重复写。
  const tokenFile = join(config.runtimeDir, TOKEN_FILENAME)
  let tokenWritten = false
  const adoptToken = (token, source) => {
    void writeLaunchToken(ctx, tokenFile, token, source).then((written) => {
      if (written) tokenWritten = true
    })
  }
  ctx.on('webserver/entry-url', (_baseUrl, entries) => {
    // entries 在 emit 返回后才完整, 见 tokenFromEntryUrls()。
    queueMicrotask(() => {
      if (tokenWritten) return
      const token = tokenFromEntryUrls(entries)
      if (token === undefined) {
        ctx.logger.error('launch token write failed: webserver/entry-url did not yield a URL-safe launch token')
        return
      }
      adoptToken(token, 'webserver/entry-url')
    })
  })

  // 2) 隐藏"打开配置文件"按钮: 上游把 hasDocument 当作"本地文档可用"信号,
  //    只有它为真时 SettingsDocumentAction 才渲染。容器无桌面且该操作无
  //    headless 兜底, 因此包 controller 实例的 describe(见文件头"上游核对")。
  //    用 ctx.inject 延迟挂载: settingsController 缺席或改名时, 本插件仍能完成
  //    登录链路, 不把 token 写入和设置页 UI 绑在同一个激活条件上。
  ctx.inject(['settingsController'], (scope) => {
    forceNoSettingsDocument(scope.settingsController, ctx.logger)
  })
}
