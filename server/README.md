# R2 Proxy Worker

API Key 认证模式的后端参考实现。客户端不再持有 R2 的 Access Key，只持有 `API_KEY`。

## 部署

```bash
cd server
npm init -y
npm install aws4fetch
npx wrangler deploy

npx wrangler secret put R2_ACCOUNT_ID
npx wrangler secret put R2_ACCESS_KEY_ID
npx wrangler secret put R2_SECRET_ACCESS_KEY
npx wrangler secret put API_KEY
```

部署后 Worker 地址形如 `https://r2-proxy.<你的子域>.workers.dev`。

## 在 App 中配置

设置 → 认证方式选「API Key」：

| 字段 | 值 |
|---|---|
| Bucket | 你的桶名 |
| Endpoint | `https://r2-proxy.<你的子域>.workers.dev` |
| API Key | 刚才写入的 `API_KEY` |
| 请求头 | 与 Worker 读取方式一致（默认 Bearer） |

## 鉴权方式

Worker 依次尝试：

1. `Authorization: Bearer <key>`
2. 环境变量 `API_KEY_HEADER` 指定的头（例如 `X-Origin-Api-Key`）
3. `X-API-Key` / `X-Origin-Api-Key`

客户端「请求头」选项与这里保持一致即可。

## 用途与边界

- 客户端不需要内置任何 R2 长期凭据
- 轮换只需改 Worker 的 `API_KEY`，不必重新分发 App
- Worker 直接透传 Range 与分片请求，客户端的分片/断点逻辑完全复用
- 每个请求都会经过 Worker，会产生 Worker 请求配额消耗；大流量场景可考虑让 Worker 只签发预签名 URL
