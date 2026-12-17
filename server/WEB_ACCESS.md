# Agents Web

网页端使用同一个 AgentsHost。手机浏览器第一次打开网页时填入现有转发密钥，并从 Windows 的 AgentsHost 托盘菜单获取配对码。配对后，网页用浏览器的安全 Cookie 恢复会话。

## 构建和运行

在 `client/` 运行以下命令。

```shell
flutter pub get
flutter build web --release --no-web-resources-cdn --web-content-hash
```

将 `client/build/web/` 与 `server/agents_web.py` 部署到网页服务器。网关依赖 `aiohttp`，提供静态页面，并通过同一个 HTTPS 地址提供 REST 和 WebSocket。配置文件由服务账户读取，与网站目录分开存放。

```json
{
  "origin": "https://agents.example.com:8769",
  "upstream": "https://127.0.0.1:18900/h/REGISTERED_HOST_ID",
  "relayKey": "EXISTING_RELAY_KEY",
  "relayFingerprint": "RELAY_CERTIFICATE_SHA256"
}
```

```shell
python agents_web.py --config gateway.json --site web --listen 0.0.0.0 --port 8769   --tls-cert fullchain.pem --tls-key key.pem
```

`origin` 必须与用户打开的 HTTPS 地址一致。转发证书指纹由网关校验。网页端的房间功能由已连接主机的能力决定。
