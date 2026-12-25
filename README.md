# 网维专家 Win 客户端发布通道

本仓库是「网维专家 Win 客户端」3.x 的公开在线更新发布仓库，用于托管：
- 版本发布说明、发布与校验脚本、GitHub Actions 校验工作流；
- GitHub Release 中的安装包、校验文件与更新元数据。

本仓库**不包含**客户端业务源码、网吧/门店配置、设备身份凭据、签名证书、私钥或任何 Secret。

客户端默认 `update_repo` 指向本仓库：`kangzhaozhe/netmaintenance-win-releases`。客户端以 GitHub Release `latest` API 作为版本真源。

## 版本规则

- 采用 SemVer：`vX.Y.Z`（例如 `v3.0.0`）。
- Git tag 与 Release 标题使用带 `v` 前缀的 `vX.Y.Z`；`update.json` 与 `manifest.json` 中的 `version` 使用不带前缀的 `X.Y.Z`。
- 客户端仅在 Release 版本高于当前版本时提示更新。

## Release 资产

每次 Release 必须包含以下三个资产：

| 资产 | 说明 |
| --- | --- |
| `NetMaintenanceWin-<version>.zip` | 安装包，zip 根目录包含 `manifest.json` 与 `App\` |
| `NetMaintenanceWin-<version>.sha256` | 文本格式：`<64位小写sha256>  NetMaintenanceWin-<version>.zip` |
| `NetMaintenanceWin-<version>.update.json` | 更新元数据：`version`、`asset_name`、`sha256`、`size`、`signed` 等 |

可选附加资产：`manifest.json`（与 zip 内清单一致，供人工核查）。

`update.json` 示例：

```json
{
  "version": "3.0.0",
  "asset_name": "NetMaintenanceWin-3.0.0.zip",
  "sha256": "<64位sha256>",
  "size": 7634714,
  "signed": false,
  "manifest": "manifest.json",
  "asset_pattern": "NetMaintenanceWin-{version}.zip",
  "generated_at": "2026-12-25T05:54:23Z"
}
```

## 客户端更新流程

1. 托盘检查 GitHub Release `latest` API，比较版本并展示更新信息。
2. 仅在用户显式确认后启动提权的 `nm-setup update`，不静默安装。
3. 下载 zip 到暂存区，校验 SHA256（Release 资产 digest 或 `.sha256` 文件）。
4. 安全解压 zip，校验 `manifest.json` 中每个文件的 SHA256 与大小。
5. 执行签名策略校验（详见下一节）。
6. 进入维护窗口，停止相关服务，备份当前 `App`，替换文件并做健康检查；失败自动回滚，成功后重启 Agent / Guard / Tray。

命令行示例：

```powershell
# 生产默认：要求所有 exe 具有有效 Authenticode 签名
.\App\nm-setup.exe --update --repo kangzhaozhe/netmaintenance-win-releases

# 仅内部测试：允许未签名包
.\App\nm-setup.exe --update --repo kangzhaozhe/netmaintenance-win-releases --allow-unsigned
```

## 签名策略

- 生产默认策略为 `RequireSigned`：`App\*.exe` 必须具有本机信任的 Authenticode 签名，否则更新被拒绝。
- `update.json` 与 `manifest.json` 的 `signed` 字段如实记录包是否已签名。
- 发布脚本默认要求 `signed=true`；只有显式传入 `-AllowUnsigned` 才允许发布 `signed=false` 的内部测试包。
- 签名证书与密码只通过构建环境或 GitHub Secrets 注入，不提交到本仓库。
- 当前 `v3.0.0` 构建产物仍未签名（`signed=false`），仅作为内部测试包；正式面向生产分发前必须使用签名证书重新出包，并确保元数据为 `signed=true`。

## 发布

在 `3.0` 工作目录完成构建后执行（`DistDir` 默认指向脚本相对路径 `..\..\dist`，即 `3.0\dist`）：

```powershell
# 仅校验本地产物并打印将执行的 gh 命令，不访问/修改 GitHub
powershell -ExecutionPolicy Bypass -File .\release-repo\scripts\publish-release.ps1 -Version 3.0.0 -DryRun -AllowUnsigned

# 发布内部测试包
powershell -ExecutionPolicy Bypass -File .\release-repo\scripts\publish-release.ps1 -Version 3.0.0 -AllowUnsigned

# 发布正式签名包（默认要求 signed=true）
powershell -ExecutionPolicy Bypass -File .\release-repo\scripts\publish-release.ps1 -Version 3.0.1

# 先创建草稿 Release，人工确认后再发布
powershell -ExecutionPolicy Bypass -File .\release-repo\scripts\publish-release.ps1 -Version 3.0.1 -Draft
```

脚本会先校验：
- `NetMaintenanceWin-<version>.zip`、`.sha256`、`.update.json` 均存在；
- zip 实际 SHA256 与 `.sha256`、`update.json` 一致，大小与版本号一致；
- zip 根目录包含 `manifest.json` 与 `App/`，清单内文件齐全且路径安全；
- `signed=true`（除非显式使用 `-AllowUnsigned`）。

校验通过后调用 `gh release view` 确认 tag 未占用，再调用 `gh release create --repo kangzhaozhe/netmaintenance-win-releases` 上传资产（若存在 `release-notes\v<version>.md` 则作为发布说明）。

## Release 自动校验

`.github/workflows/verify-release.yml` 在 Release `published` 时自动运行，也支持 `workflow_dispatch` 手动指定 tag：

- 通过 GitHub API 获取 Release 并下载全部资产；
- 校验 zip 的 SHA256 与 `.sha256`、`update.json` 一致；
- 校验 `update.json` 的版本、资产名、大小、SHA256 与签名标记；
- 校验 zip 包含根级 `manifest.json`、`App/`，且清单内文件均存在、路径无穿越；
- 当 `signed=true` 时校验 `App\*.exe` 的 Authenticode 签名；`signed=false` 输出未签名内部测试包告警。

## 仓库边界

- 本仓库只保存发布通道相关内容；业务源码在私有开发仓库维护。
- 请勿在本仓库提交证书、私钥、密码、门店信息或设备身份数据。
