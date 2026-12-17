# ADR-001：目录范围与授权策略

- 状态：Accepted（命中实测已通过，已落地）
- 日期：2026-12-04
- 决策驱动：用户要求"一次 Picker 授权替代三次权限弹窗 + 可勾选个人目录任意层级子文件夹"

## 背景

V1 只扫桌面/文档/下载三个公共目录，启动时需分别申请三个 `READ_WRITE_*_DIRECTORY` 权限。参考文档（4.自定义添加/移除索引目录）给出 Picker + 持久化授权路线，但其中 `new FileUri(uri).path` 直接交给 Rust readdir 是未验证假设；此前文档评估已把它列为阻断问题。

## 决策

1. 移除 `READ_WRITE_DESKTOP_DIRECTORY` / `READ_WRITE_DOCUMENTS_DIRECTORY` / `READ_WRITE_DOWNLOAD_DIRECTORY` 三个权限声明，**全走 Picker URI 授权**（直接替代，不留兜底）。
2. 目录选择页允许勾选个人目录下**任意层级子文件夹**作为索引根。
3. 目录树枚举采用**根授权 + 应用侧 fileIo 递归列出**：Picker 只点一次拿到个人根目录，子树在应用内列出供勾选。
4. 默认勾选桌面/文档/下载三个子目录。
5. 推进前置条件：**先实测 Picker→path→Rust readdir 链路**。通过才正式开工；不通过则回退到"叠加保留三权限"方案。

## 实测结果（2026-12-04，2in1 模拟器）

| 验证项 | 结论 | 证据 |
| --- | --- | --- |
| Picker 能否选到用户根目录 | **能**，但要走 `存储位置 → user → 个人`；侧栏「主页」这一层是禁用项，选不中 | 选中后 uri=`file://docs/storage/Users/currentUser` |
| URI → 沙箱路径 | **成立** | `path=/storage/Users/currentUser` |
| `persistPermission` | **成立**，前提是声明 `ohos.permission.FILE_ACCESS_PERSIST`；否则报 `201` | persist=true activate=true |
| 权限级别 | `FILE_ACCESS_PERSIST` 为 `normal` + `system_grant`（API 11 起），声明即授予，**不需要 ACL、不弹窗** | SDK `PermissionDefinitions.json` |
| Rust readdir 用户根 | **成立** | exists=true isDir=true readdirOk=true entries=10 |
| 跨重启是否失效 | **不失效**，冷启动直接读目录成功，无需重新授权 | 冷启动 `cold readdirOk=true entries=10`；主界面重启后 `已索引 26` 且不再弹授权 |

早期 `201` 失败是 `persistPermission` 缺少权限声明导致，不是 Picker 本身失败——Picker 那次已返回 errorcode=0。

## 落地实现

- 授权层：`data/service/RootAuthService`（Picker + persistPermission + activatePermission + URI→path；优先申请 `READ_MODE | WRITE_MODE`，失败降级 `READ_MODE`，冷启动 `activate` 同样先 RW 后 RO；写权限用于「移入回收站」等用户主动文件操作）
- 持久化：`data/repository/RootAuthStore`（Preferences 存 uri/path/label，不存任何文件内容）
- 目录派生：`data/repository/ScanRootRepository`（授权根 + `Desktop`/`Documents`/`Download`）
- 服务编排：`data/service/ScanRootManager`（冷启动激活、授权、勾选状态与扫描配置；2026-12-17 从 `domain/` 迁至 `data/service/`，因为其依赖 `@kit.*` 与 data 层，不放纯逻辑目录；纯规则留在 `domain/` 的 `SelectionModel` / `ExcludePolicy` / `RootExpansion` / `ScanConfig`）
- 已删除：`PermissionService`、三权限声明与对应 reason 资源、诊断探针页与 `probeReaddir`

## 后果

- 正面：启动一次授权即可，上架权限面从 3 个目录权限 + 1 个持久化权限缩到**只有 `FILE_ACCESS_PERSIST` + `WINDOW_TOPMOST`**（后者为全局快搜悬浮窗置顶所需，`normal` 级别，见 `docs/SPEC-QUICK-LAUNCHER.md`）；目录范围不再受三个公共目录限制。
- 负面 / 演进状态（2026-12-17 复核更新）：
  - 任意层级子目录树勾选**已落地**（见 ADR-002 与 `DirectoryScopeSheet.ets`）。
  - **不提供应用内手动撤销目录授权（2026-12-17 产品决策）**：`DirectoryScopeSheet` 不再包含撤销入口，`SearchViewModel` / `ScanRootManager` / `RootAuthService` 中对应的手动撤销方法与调用链已删除。用户如需收回授权，可在系统设置中管理该应用的权限/数据或卸载应用。应用只保留系统侧授权失效后的自动清理：冷启动 `RootAuthService.activate()` 返回 `revoked`（永久错误）时，`ScanRootManager.initialize()` 通过 `RootAuthStore.clear()` 清理陈旧记录、清空当前勾选并在未授权态引导重新授权；返回 `transient_error` 时保留原授权与范围并提示稍后重试。`RootAuthStore.clear(): Promise<boolean>` 在 delete/flush 失败时返回 `false`，不再静默 resolve。
  - **授权失效区分两类**：`RootAuthService.activate()` 返回 `active`（含 `rw`/`ro` 模式）/ `revoked`（永久错误码：清陈旧授权记录并提示重新授权）/ `transient_error`（系统服务瞬时失败：**保留**原授权与范围，只提示稍后重试，绝不误清）。目录读取/保存失败在范围抽屉展示错误条；Rust 对不可读根/目录不再当作空目录，而是保留旧子树或报错并在 `EngineStatus.error/failedCount` 暴露。
  - **只读回退与重新授权**：首次/冷启动优先申请 RW，失败降级 RO；主工作台在只读模式下删除返回 `no_permission` 后会引导重新走 Picker 获取写权限（`SearchViewModel.reauthorizeForWrite() → ScanRootManager.authorize()`，以实际授权模式提示；仍为 RO 时如实提示失败）；全局快搜遇到只读授权仅 toast「缺少写入权限」，不拉起 Picker（需回主工作台重新授权）；实际是否 RW 由 `RootAuthService` 记录的授权模式判定，移入回收站失败时如实提示。
  - 权限适用性边界：`FILE_ACCESS_PERSIST` 仅持久化用户通过 Picker 授权的个人目录子树；应用不申请公共目录 READ_WRITE 三权限。
- 追问结论：架构底座（rkyv/双缓冲/分页）本轮不动；本 ADR 只解决目录范围与授权。

## 关联

- `docs/FEATURE-GAP.md` 第二节"真正漏掉的功能"、第四节分支 2
- `docs/GLOSSARY.md` 中 ScanRootEntry / Preferences 持久化 / 冷启动 URI 激活条目
