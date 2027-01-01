# Fork 本地更改与上游同步说明

本仓库是 [OpenListTeam/OpenList-Frontend](https://github.com/OpenListTeam/OpenList-Frontend)
的 fork，在上游 `main` 之上保留以下本地更改。每周六由
`.github/workflows/sync_upstream.yml` 检查上游是否有新的正式发版，
有则自动同步并按该版本号发版，没有则保持不动，规则见文末。

## 本地更改清单

代码注入点（文件内有 `fork 注入点` 注释，同步时靠合并/cherry-pick 自动保留）：

- `src/pages/home/folder/ListItem.tsx`：文件行悬浮快捷按钮（下载/分享等）、
  为按钮预留列宽与定位父级。
- `src/pages/home/folder/context-menu.tsx`：单文件「下载」改为直接打开直链，
  不再走批量下载。

整文件覆盖（同步时若冲突，自动从备份分支恢复本文件，不要把官方版本合并回来）：

- `src/pages/home/toolbar/Share.tsx`：精简分享弹窗（删除分享 ID、备注、
  解压文件夹、排序、自述文件、头部等官方元素；有效期改为下拉预设，
  默认 2 天；确认后新增「复制并关闭」）。文件头注释有完整差异说明。
  2026-12-10 同步时把三处 `whiteSpace` 属性改为 `css` 写法，以适配
  当前 hope-ui 的类型（视觉效果不变）。
- `.github/workflows/build_release.yml`：fork 自包含发版流程（无 GPG/
  Crowdin/npm 依赖；构建时从官方 release 拉 zh-CN 语言包）。语言包版本
  由发版版本号自动推导（去掉 `-forkN` 等后缀），无需再手动改
  `I18N_REF`。上游已在 #740 移除 lite 精简版构建，因此 fork 发版只产出
  标准版 + `i18n.tar.gz`。

同步机制本身：

- `.github/workflows/sync_upstream.yml` + `.github/scripts/sync_upstream.sh`
  （每周六 03:00 UTC / 北京时间 11:00 检查；也可手动触发，手动时可勾选
  force 跳过正式发版检查强制同步）。
- 本文件。

已移除的上游专属工作流（2026-12-10 首次设置时删除；在 fork 里依赖
上游 secrets/基础设施，只会报错或与同步竞态；翻译与格式化成果会随
上游同步带入）：

- `.github/workflows/sync_repo.yml`（上游 Gitee 镜像）
- `.github/workflows/i18n_sync.yml`（上游 Crowdin/i18n 机器人）
- `.github/workflows/format.yml`（上游自动格式化机器人）

## 每周同步规则

0. 先检查上游最新正式发版（`main` 可达的最新稳定版 `vX.Y.Z` tag）：
   该版本在本 fork 已有 Release 时直接结束，不做任何改动——上游只有
   提交、没有正式发版时不同步。手动触发时勾选 force 可跳过此检查。
1. 动手前先把当前 `main` 推到 `backup/pre-sync-<UTC 时间>` 备份分支。
2. 优先合并上游 `main`，干净合并则所有本地更改自动保留。
3. 合并冲突时：重置到上游，逐个 cherry-pick 本地提交；仍冲突的提交
   跳过（完整保留在备份分支），并在运行摘要和自动创建的 issue 中报告。
4. 有提交被跳过时，自动从备份分支恢复「整文件覆盖」与同步机制文件，
   保证发版与下周同步不中断；若上游改动过 `build_release.yml` 或
   `Share.tsx`，恢复后请对照上游 diff 复核一次。
5. `.github/workflows/` 目录整体保持同步前状态：GitHub Actions 的
   GITHUB_TOKEN 无权推送 workflow 文件变更，强行合并会导致整次同步
   被拒绝。因此上游对 workflow 文件的改动不会自动应用，同步会在
   issue 中列出改动文件供人工复核后手动应用（上游改 workflow 的
   频率很低，通常只是 Node 版本号之类的小改动）。
6. 同步后镜像上游 tag（已有 Release 的 tag 与本次待发版 tag 除外），
   并以最新上游版本号触发 `build_release.yml` 发版；该版本已有
   Release 时跳过。

备份分支会随同步次数累积，确认无用后可手动删除旧的 `backup/pre-sync-*`。
