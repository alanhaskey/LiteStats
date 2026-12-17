# Lite Stats · 可选 DSH 余额桥接（macOS）

只看 Token 或用同一账户的官方 API Key 查余额时，不需要此插件。

这是一个第三方 Host 插件，不随 Lite Stats 自动安装。**只有你主动安装并启用后**，它才会请本机 DeepSeek Harness（DSH）用已登录的 DeepSeek 账号查询充值余额。不需要 API Key。插件不直接发网络请求，不读取凭据、账号资料、会话、配置或旧缓存。

## 手动安装和移除

仅适用于已核对的官方 DSH `0.3.0-rc.3` 及其 `deepseekAccount` 服务。版本不符请勿跳过兼容性检查。Host 必须和 Lite Stats 在同一台 Mac、同一系统用户下运行。多个 Host 共用同一路径，请只在一个运行实例中启用。

1. 先检查本目录的 `index.js`、`package.json` 和 `cordis.patch.yml`。Host 插件在 DSH 进程内运行；本地安装会链接源码目录，后续修改也可能生效。
2. 如同意写入下述缓存，在 DSH 的「插件 → 添加插件」中输入此目录的**绝对路径**，确认安装并启用。也可在 Lite Stats 仓库根目录使用以下命令（把 `PROFILE` 替换为你正在使用的 profile 名称，**不要两种方式都执行**）：

   ```sh
   dsh plugin --profile PROFILE add ./tools/dsh-balance
   ```

3. 按 DSH 提示重启对应 Host，在 DSH 内正常登录。已登录时启动即查询，此后约每 1 分钟一次；启动后才登录，需等下一轮。可在 Finder 用「前往文件夹」打开 `~/Library/Application Support/LiteStats/`，查看 `dsh-balance.json` 的修改时间；退出账号后文件应消失。
4. 停用或卸载请使用同一个 profile 的插件页，或执行 `dsh plugin --profile PROFILE remove dsh-litestats-balance`，按提示重启。若 Host 被强制终止或目录不可写，可能残留缓存；停用后可手动删除上述文件及同目录的 `dsh-balance.json.<UUID>.tmp`，不要删除整个 LiteStats 目录。

## 数据与边界

唯一输出为 `~/Library/Application Support/LiteStats/dsh-balance.json`，例如：

```json
{"amount":"12.34","currency":"CNY","timestamp":1800000000}
```

- `amount` 原样保留官方十进制字符串（包括 `0E-16`），不经浮点转换。只选充值钱包；单文件只放一种币，先选 CNY，没有才选 USD。此优先级是本插件的选择，不换汇、不累加、不含赠金。
- `timestamp` 为成功查询时的 Unix 秒。先在同目录以 `0600` 独占创建临时文件，再重命名替换。文件是明文，同一系统用户的其他程序也能读取。
- 启动清理上次残留；收到退出事件、查询返回 `null`、无有效充值钱包或插件正常卸载时清除缓存。退出前发出的请求即使晚到也不会回写。查询失败不把余额改成零，不更新旧时间戳；读取方应判断时间是否过期。
- 只调用 `ctx.deepseekAccount.getBalance(client)` 并监听 `deepseek-account/signed-out`。无独立 UI，调用元数据使用已锁定的 DSH 发行版号、Host 默认语言和当次 UTC 偏移秒数，不读取 DSH 界面偏好。若账号服务未挂载，Cordis 不会启动插件。

## 核对依据与测试

2026-12-17 核对官方源码 `deepseek-ai/deepseek-harness` 的提交 `d87fa15ef2c744cab21b4684eb7bd3d882c36a39`：

- [Host 插件依赖和生命周期](https://github.com/deepseek-ai/deepseek-harness/blob/d87fa15ef2c744cab21b4684eb7bd3d882c36a39/docs/user/develop/basic/index.md) · [bundle 与本地安装](https://github.com/deepseek-ai/deepseek-harness/blob/d87fa15ef2c744cab21b4684eb7bd3d882c36a39/docs/user/develop/basic/publish.md)
- [账号 API 和退出事件](https://github.com/deepseek-ai/deepseek-harness/blob/d87fa15ef2c744cab21b4684eb7bd3d882c36a39/docs/subsystems/account.md) · [结果类型](https://github.com/deepseek-ai/deepseek-harness/blob/d87fa15ef2c744cab21b4684eb7bd3d882c36a39/packages/account/deepseek-account/src/types.ts) · [充值及赠金映射](https://github.com/deepseek-ai/deepseek-harness/blob/d87fa15ef2c744cab21b4684eb7bd3d882c36a39/packages/account/deepseek-account/src/details.ts)
- 交叉核对官方 npm 包 `@deepseek-ai/dsh-base` 的 `cordis.patch.yml`、`@deepseek-ai/dsh-deepseek-account` 的 `src/` 和 `@deepseek-ai/dsh-client-ui-settings-account` 的 `lib/client.js`（均为 `0.3.0-rc.3`）。客户端构建内联该精确版本；`engines.dsh` 同时用于兼容性检查与请求版本，不能直接改成版本范围。

仓库根目录执行 `node --test tools/dsh-balance/index.test.js`（已在 Node.js 25.9.0 验证，无须安装依赖）。测试使用模拟 Host、模拟时钟和本目录内的临时 HOME，实际执行文件写入、替换与删除。未安装插件、启动真实 DSH、验证真实登录/网络响应或测试 Lite Stats 读取端。
