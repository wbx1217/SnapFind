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

- 授权层：`data/service/RootAuthService`（Picker + persistPermission + activatePermission + URI→path）
- 持久化：`data/repository/RootAuthStore`（Preferences 存 uri/path/label，不存任何文件内容）
- 目录派生：`data/repository/ScanRootRepository`（授权根 + `Desktop`/`Documents`/`Download`）
- 领域编排：`domain/ScanRootManager`（冷启动激活、授权、撤销、勾选状态）
- 已删除：`PermissionService`、三权限声明与对应 reason 资源、诊断探针页与 `probeReaddir`

## 后果

- 正面：启动一次授权即可，上架权限面从 3 个目录权限 + 1 个持久化权限缩到**只有 `FILE_ACCESS_PERSIST`**；目录范围不再受三个公共目录限制。
- 负面 / 演进状态（2026-12-06 更新）：
  - 任意层级子目录树勾选**已落地**（见 ADR-002 与 `DirectoryScopeSheet.ets`）。
  - 授权失效（用户删除目录/系统清理）尚无 UI 提示，当前 Rust 静默跳过。
  - 撤销授权入口暂未暴露到 UI，`ScanRootManager.revoke()` 已精简移除（底层 `RootAuthService.release()` 保留备选）。
- 追问结论：架构底座（rkyv/双缓冲/分页）本轮不动；本 ADR 只解决目录范围与授权。

## 关联

- `docs/FEATURE-GAP.md` 第二节"真正漏掉的功能"、第四节分支 2
- `docs/GLOSSARY.md` 中 ScanRootEntry / Preferences 持久化 / 冷启动 URI 激活条目
