# dsh-termux — 预编译 Termux 部署方案(方案二)

[English](README.md) | 简体中文

---

将打过补丁的 [`@deepseek-ai/dsh`](https://github.com/deepseek-ai/deepseek-harness)
全局安装到 Termux,**完全无需编译**:原生模块(`node-pty`、`koffi`)已为
**android-arm64** 预编译(N-API,跨 Node 版本 ABI 稳定),不需要 `clang`、
`cmake`、NDK,也不用等待数分钟的编译。

## 安装 — 两种模式

两个 tarball 都随最新的 GitHub Release 发布；也可以本地构建后用
`npm i -g ./dsh-termux-full.tgz` 安装。

### 全量模式(完全自包含,约 110MB)— 推荐

```bash
npm i -g https://github.com/y0u41/deepseek-harness-termux/releases/latest/download/dsh-termux-full.tgz
dsh web
```

> **本模式不需要 setup 步骤** —— 包内包含完整打过补丁的 dsh,`dsh` 直接链接到
> `lib/bin.js`,不会运行任何生命周期脚本。受 npm 12 影响的是下方的精简模式。
>
> **npm 12 及以上:精简模式必须运行 `dsh-termux-setup`。** npm 12 默认不执行依赖的
> `postinstall`,除非被加入 `allowScripts` 白名单,而且它仍然以 0 退出 —— 所以只执行
> `npm i -g` 会留下一个空包(`dsh: command not found`)。`dsh-termux-setup` 是普通
> bin,一定会被执行;`dsh-termux` 启动器在发现部署缺失时也会自动执行 setup,因此全新安装后
> 直接运行 `dsh-termux web` 也可以(`dsh` 命令本身要等 setup 完成、dsh 本体安装后才存在)。

把**整个打过补丁的 dsh + node_modules**(含原生模块与 sharp wasm)打包成一个
自包含产物,普通 `npm i -g` 即可,无需 postinstall。与参考的 `dsh-termux` 包
行为一致:冷 npm 缓存时 npm 仍可能联网校验依赖;热缓存(或曾装过)时直接从包内
安装,很快。

### 精简模式(小,约 360KB)

```bash
npm i -g https://github.com/y0u41/deepseek-harness-termux/releases/latest/download/dsh-termux.tgz
dsh-termux-setup   # npm 12 起必须显式执行，postinstall 默认被拦截
dsh web
```

`dsh-termux-setup` 从 npm registry 拉取 `@deepseek-ai/dsh`(npmjs→npmmirror 自动
回退)、应用内置补丁、放入预编译原生模块。产物小;安装时需要联网。仅当在意
~110MB 下载体积时选择此模式。

## `dsh-termux-setup` 做的事(精简模式)

顺序很重要:`npm install` 在 dsh 目录内会执行 `reify()`,删掉所有不在 dsh 依赖树
中的包 —— 包括下面的平台 shim。所以凡是通过 npm 安装的东西都必须在写 shim **之前**
完成。

1. `npm install -g --ignore-scripts @deepseek-ai/dsh@<固定版本>`(只下载,不编译;registry 失败会自动回退 npmjs → npmmirror)
2. `npm install --no-save --package-lock=false --ignore-scripts @img/sharp-wasm32`
   (sharp 的 WebAssembly 回退——attachment 插件在 android-arm64 上启动必需)
3. 应用 `patches/` 里的 Android 源码补丁(`-F0` 精确匹配,不做模糊匹配);关键补丁失败会中止安装
4. 放入预编译原生模块:
   - `node-pty/build/Release/pty.node`
   - `koffi/build/koffi/android_arm64/koffi.node`
   - `@deepseek-ai/node-addon-system-android-arm64`(flock shim)
   - `@vscode/ripgrep-android-arm64`(rg shim)
5. 验证原生模块可加载,最后运行 `dsh --version` 作为最终检查
6. 修改 `dsh/lib/bin.js` 的 shebang,让 `dsh` 命令自动带上 `--expose-internals`(HMR 插件需要)

整个流程幂等——重复安装会重新应用补丁并重新放置原生模块(npm 会先重新解包 `dsh`)。

## 环境要求

- **arm64(aarch64)** 的 Termux——本包只提供 android-arm64 二进制
- Node.js `>= 26.13.1`(dsh `engines` 中受支持的分支;补丁 09 的启动回退依赖 Node 26 的内部模块表,已在 v26.15.1 验证)
- `patch`(`pkg install patch`)——精简模式应用源码补丁时需要

## 维护者:重建预编译包

在一台 arm64 Termux 设备上执行:

```bash
# 1. 先得到一份可用的打补丁安装(顺便把原生模块编译出来)
bash install.sh
# 2. 打包(默认两种模式都打)
DSH_DIR="$(npm root -g)/@deepseek-ai/dsh" bash scripts/build-prebuilt.sh
#    MODES=layered 或 MODES=full 只打其中一种
# 3. 两个 tarball 的用法自行决定:
#    - 上传到 GitHub Release,再把 README 指向 releases/latest/download/<文件名>
#    - 或直接传给对方: npm i -g ./dsh-termux-full.tgz
```

原生模块是 N-API,因此 `dsh` 升级后仍可继续使用;只有当 `install.sh` 的补丁
针对新版本 dsh 更新时,才需要同步提升 `install.js` 里的 `DSH_VERSION` 并重建。

## 说明

- `dsh` 命令(由 `@deepseek-ai/dsh` 自身安装,或由全量包内置)通过修改后的
  shebang 自动带上 `--expose-internals`。
- 移动端 UI / 搜索等插件**不会**随本包安装;首次启动后可用
  `dsh plugin --profile web add ...` 自行添加。
