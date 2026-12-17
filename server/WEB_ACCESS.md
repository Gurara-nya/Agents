# Agents Web

一个网页入口可以连接同一转发服务器下的多台电脑。浏览器首次输入转发密钥和 6 位配对码。配对码可从 Windows 的 AgentsHost 托盘菜单获取，Ubuntu 运行 `agents-host pair`。切换电脑时选择「断开 · 切换主机」，输入另一台电脑的配对码或从已配对列表中选择。旧主机先从列表选择再配对。

网页网关用独立的 HttpOnly Cookie 记录本浏览器的转发授权和各台主机的配对。有效期 30 天，清除网站数据后需重新验证。每个标签页的 API 和 WebSocket 地址都包含目标主机编号。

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
  "upstream": "https://127.0.0.1:18900",
  "relayKey": "EXISTING_RELAY_KEY",
  "relayFingerprint": "RELAY_CERTIFICATE_SHA256"
}
```

```shell
python agents_web.py --config gateway.json --site web --listen 0.0.0.0 --port 8769   --tls-cert fullchain.pem --tls-key key.pem
```

`origin` 必须与用户打开的 HTTPS 地址一致。转发证书指纹由网关校验。多主机模式使用转发服务器根地址，转发服务和自动匹配的主机需升级到 1.20。原先带 `/h/主机编号` 的配置仍可指定单台主机，在该配置中增加 `"multiHost": true` 则可保留旧设备 Cookie 并启用多主机模式。网页端的房间功能由已连接主机的能力决定。
