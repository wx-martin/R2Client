# R2Client

一个原生 iOS 的 Cloudflare R2 传输客户端：SwiftUI 界面、SigV4 直签、分片上传与断点续传、分片下载与断点续传、凭据写入本地 SQLite。

```
R2Client/
├─ R2Core/                        可独立编译、可单测的传输内核（纯 Foundation）
│  ├─ Sources/R2Core/
│  │  ├─ Crypto/                  SHA-256、HMAC-SHA256、SigV4
│  │  ├─ Core/                    模型、分片规划、重试策略、速率计
│  │  ├─ HTTP/                    HTTP 抽象、S3 XML 解析
│  │  ├─ Client/                  R2 客户端（对象、分片、列表）
│  │  ├─ Storage/                 TransferStore 协议、SQLite 实现、内存实现
│  │  └─ Services/                上传、下载、协调器
│  └─ Tests/R2CoreTests/          9 组测试，含 AWS 官方签名向量
├─ R2Client/                      iOS App（SwiftUI）
│  ├─ App/                        入口、状态模型、SQLite 装配
│  ├─ Transport/                  URLSession 传输适配
│  ├─ Views/                      传输 / 文件 / 设置
│  └─ DesignSystem/               主题与格式化
├─ ShareExtension/                可选：系统分享面板入口（需 App Group）
├─ server/                        API Key 模式的代理 Worker 参考实现
├─ scripts/                       图标生成、测试脚本、签名向量校验
└─ .github/workflows/             云 macOS 构建与测试
```

## 设计要点

**签名在客户端完成。** `R2Core/Crypto` 是完整的 SigV4 实现，不依赖 CryptoKit，因此在 macOS、Linux、Windows 上产出完全一致的签名。测试用 AWS 官方测试向量锁定正确性（`GET Object with Range` → `f0e8bdb8…`，`PUT Object` → `98ad7217…`）。

**上传用 `UNSIGNED-PAYLOAD`。** TLS 之下这是 R2 的推荐做法，也避免上传前把整个文件读一遍算哈希，大文件少一次全量 IO。

**断点靠双向对账。** 上传恢复时先 `ListParts` 拉服务端已有分片，只保留「本地记录存在 + 服务端存在 + 尺寸一致」的分片，再补传剩余部分。本地状态过期不会污染完成请求。

**下载直接写最终偏移。** 分片用独立 `FileHandle` 写到 `.parting` 文件的对应 offset，成功后改名。没有拼接阶段，也不产生第二份磁盘写入。

**暂停即停止。** 每个分片完成就落盘进度，`pause` 取消任务后状态保留，`resume` 从持久化进度继续。启动时所有非终态任务一律标为 `paused`，不会出现崩溃重启后的传输风暴。

## 配置 R2

1. Cloudflare Dashboard → R2 → 创建桶。
2. R2 → Manage R2 API Tokens → 创建 Token，权限 `Object Read & Write`，限定该桶。
3. 记录 Account ID、Access Key ID、Secret Access Key。
4. 桶设置里给 CORS 加上客户端来源（App 直连不需要 CORS，浏览器调试才需要）。

在 App 的「设置」页填入以上信息并保存，凭据写入 `Application Support/R2Client/r2client.sqlite`，文件带 `completeUntilFirstUserAuthentication` 数据保护。

## 认证模式

设置页可在两种模式之间切换，二者共用同一套分片、断点与重试逻辑。

### S3 密钥（默认）

设备持 Access Key / Secret，本地生成 SigV4 直连 R2。凭据只在本机与 R2 之间流转。

### API Key

设备只持有一个 API Key，请求发往你的代理服务，路径与 S3 完全一致：

```
PUT  {endpoint}/{bucket}/{key}?partNumber=1&uploadId=...
GET  {endpoint}/{bucket}/{key}          Range: bytes=...
POST {endpoint}/{bucket}/{key}?uploads
```

代理用真实 R2 凭据签名转发。请求头支持三种写法：

| 选项 | 实际发送 |
|---|---|
| `Authorization: Bearer` | `Authorization: Bearer <key>` |
| `X-API-Key` | `X-API-Key: <key>` |
| `X-Origin-Api-Key` | `X-Origin-Api-Key: <key>` |

参考实现见 `server/worker.js`，部署步骤见 `server/README.md`。切换模式不影响已有传输记录，未完成的断点任务在下次继续时使用新凭据。

## 外部文件接入

三条来源全部落到同一个上传队列：

| 来源 | 机制 | 需要 entitlement |
|---|---|---|
| 「用其他应用打开」 | `CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace` | 否 |
| AirDrop / 文件 App 拖放 | 同上，系统经 `onOpenURL` 交付 | 否 |
| 系统分享面板 | Share Extension + App Group | 是 |

前两条开箱可用：`RootView.onOpenURL` 收到文件后复制进沙盒、入队上传，key 形如 `uploads/2026-12-05/<8位随机>-<原名>`。

第三条取决于描述文件是否授予 App Groups：免费 Apple ID 不授予；自备 p12 则要先判断——用 `scripts/inspect-profile.py` 查看 `App Groups` 字段。含则按 `project.yml` 底部注释启用 Share Extension，并把 `Persistence.appGroupID` 改成描述文件授权的值；不含则保持现状，前两条已覆盖「其他 App 分享到本 App」的使用场景。

## p12 自签装机（轻松签）

用自备 p12 + 描述文件重签，有三条与免费 Apple ID 不同的规则。

### 1. 不要改 Bundle ID

描述文件里的 `application-identifier` 绑定 `TeamID.BundleID`。把 `com.example.r2client` 改成别的值，签名与描述文件就不匹配，安装阶段会直接失败。

唯一例外：描述文件用的是通配符 App ID（`TEAMID.*`），这时可以改。

### 2. 先确认证书能力

```bash
python scripts/inspect-profile.py profile.mobileprovision --udid <设备UDID>
```

输出直接给出四个决定性的字段：

| 字段 | 含义 |
|---|---|
| 类型 | Enterprise / Ad-Hoc（需 UDID）/ App Store（不能自签） |
| App Groups | 是否包含 `com.apple.security.application-groups` |
| 过期时间 | 剩余天数，负数表示已过期 |
| UDID 检查 | Ad-Hoc / Development 下必须命中 |

### 3. App Groups 决定分享入口

- **含 App Groups** → 可按 `project.yml` 底部注释启用 Share Extension，同时把 `Persistence.appGroupID` 改成描述文件里授权的值
- **不含 App Groups** → 保持现状，分享走 Document Types（已启用，无需 entitlement）

启用扩展时要注意：主 App 和扩展是两个 target，各需一份描述文件；轻松签重签时要开启深度签名，否则 `PlugIns/R2ShareExtension.appex` 不会被重签，安装会失败。

### 装机步骤

```text
1. Actions → build-ipa → 下载 R2Client-unsigned.ipa
2. 轻松签 → 导入 → 选择该 IPA
3. 证书管理 → 导入 .p12（含私钥）+ .mobileprovision
4. Bundle ID 保持不变（除非描述文件是通配符）
5. 若含扩展，开启深度签名
6. 安装 → 设置 → 通用 → VPN 与设备管理 → 信任
```

## 构建

没有 Mac 也能出 IPA：

```
推送到 GitHub → Actions → build-ipa → 下载 R2Client-unsigned.ipa
```

工作流会 `xcodegen generate` 后以 `CODE_SIGNING_ALLOWED=NO` 编译，产出未签名包，再交给轻松签 / AltStore 重签安装。

本地需要 macOS 时：

```bash
brew install xcodegen
xcodegen generate
open R2Client.xcodeproj
```

## 测试

```bash
cd R2Core
swift test --parallel
```

覆盖范围：

| 测试文件 | 覆盖内容 |
|---|---|
| `CryptoTests` | SHA-256 已知向量、增量哈希与一次性哈希一致、文件哈希 |
| `SigV4Tests` | AWS 官方 GET/PUT 向量、URI 编码、query 排序、session token |
| `PlannerTests` | 分片切分、余数片、上限抬升、下载分块保留进度 |
| `RetryPolicyTests` | 指数退避、封顶、可重试判定、取消不重试 |
| `XMLAndFormattingTests` | S3 XML 解析、ETag 归一、字节与速率格式化 |
| `R2ClientTests` | 列表、HEAD、Range、删除、签名头存在性 |
| `UploadServiceTests` | 分片装配顺序、单 PUT 路径、断点不重传、重试、空文件拒绝 |
| `DownloadServiceTests` | 分块正确性、单块全量、断点续传、远端变更重置、404 |
| `TransferEngineTests` | 入队完成、恢复暂停、取消、重复入队复用 |
| `AuthModeTests` | API Key 头格式、无 SigV4、旧配置兼容、该模式下分片复用 |

所有传输测试跑在 `MockR2Server` 上，不触网。

签名向量可用 `python scripts/verify_vectors.py` 独立复算。

> 测试与脚本中出现的 `AKIAIOSFODNN7EXAMPLE` / `wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY` 是 AWS 官方文档公开的示例凭据，用于锁定 SigV4 测试向量，不是真实密钥。

## 数据库

```sql
CREATE TABLE transfers (
    id TEXT PRIMARY KEY, kind TEXT, object_key TEXT, state TEXT,
    updated_at REAL, payload BLOB
);
CREATE TABLE credentials (
    id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB, updated_at REAL
);
```

WAL 模式，`synchronous=NORMAL`。每次分片完成写一行，写入频率与传输速度无关。

## 已知边界

- 单文件小于 64 MB 且小于阈值时走单次 PUT，此路径不可断点（S3 单 PUT 无恢复语义）。
- 分片大小下限 5 MB 由 S3 规定，低于该值的设置在 `Planner` 中会被抬升。
- 下载校验以 `Content-Length` 与分块完整性为准，未做 MD5 逐块校验（R2 的分片 ETag 不是内容 MD5）。
- 后台传输使用前台 `URLSession`；App 被系统挂起时传输会暂停，回到前台继续。
- API Key 模式依赖代理，代理需实现上表的 S3 路径语义；参考实现已覆盖全部所需端点。
- 分享面板入口需要 App Group，免费签名装机时该路径不可用，其余两条不受影响。
