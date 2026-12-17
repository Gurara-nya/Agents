# 远程访问：多台电脑共用一台转发服务器（主机 1.10.0 起）

每台电脑上的 AgentsHost 只监听自己的 `127.0.0.1:18820`。想在外面用手机或另一台电脑连回这些电脑，可以借一台有公网 IP 的 Linux 服务器做转发：

```text
                     你的 Linux 服务器（公网 IP，TCP 18900，自签证书）
                     agents_relay.py：登记主机、按主机编号转发
手机 / 电脑客户端 ──TLS──►│                                       │◄──TLS── 家里台式机上的 AgentsHost（主动连出）
 「经转发服务器」          │  /relay/v1/hosts  在线主机列表        │◄──TLS── 公司笔记本上的 AgentsHost（主动连出）
  选一台主机               │  /h/<主机编号>/…  转给那台主机         │◄──TLS── ……
```

- 电脑这边不用开端口、不用公网 IP：主机自己连到服务器，保持一条控制连接和几条空闲数据连接，断线按 2、4、8……60 秒的间隔自动重连。
- 服务器上只运行一个单文件程序 `agents_relay.py`（只依赖 Python 3.8+ 标准库，证书用系统的 openssl 生成），不需要域名、Caddy 或 nginx。
- 主机和客户端都按证书指纹认服务器；每个请求都要带转发密钥。配对码、设备令牌仍由每台主机自己校验，所以客户端要分别和每台主机配对一次。

1.20 起，在主机设置里可指定本机的主机 ID，最多 32 个英文字母、数字、下划线或连字符，以字母或数字开头，忽略大小写。同一服务器上不能重名。留空时使用自动编号。修改 ID 或显示名称后，设备仍通过原自动编号访问这台电脑。

## 一、在服务器上装转发服务

从 [1.20.1 发行版下载转发程序](https://github.com/Gurara-nya/Agents/releases/download/host-v1.20.1/agents_relay.py)，支持区分客户端和主机 MSI，以及移除主机后要求重新设置 ID。把文件放到服务器上，以 root 身份运行下面的命令。

```bash
sudo python3 agents_relay.py install --port 18900 --open-firewall
```

它会把程序复制到 `/opt/agents-relay/`，创建系统用户 `agents-relay`，在 `/var/lib/agents-relay` 生成配置、转发密钥和自签证书，安装并启动 systemd 服务 `agents-relay`，并在正在运行的 ufw / firewalld 里放行端口。云厂商控制台的安全组要另外放行 TCP 18900。最后会打印：

```text
  端口        18900
  转发密钥    （一串随机字符）
  证书指纹    F7:0B:79:……（SHA-256）
```

这三项和服务器的公网 IP 就是主机和客户端要填的全部信息。随时可以用 `sudo python3 /opt/agents-relay/agents_relay.py info` 再看一次。

## 二、每台电脑装主机时填写

MSI 安装向导的第二页「通过转发服务器远程访问（可选）」：

| 字段 | 填什么 |
| --- | --- |
| 服务器地址 | 服务器公网 IP |
| 端口 | 18900（和 info 一致） |
| 转发密钥 | info 显示的转发密钥 |
| 本机名称 | 客户端主机列表里显示的名字，默认是电脑名 |
| 证书指纹 | 可以不填：第一次连上时记住；填了就只认这一张 |

装完主机启动后自动连上。以后在托盘菜单「主机设置（远程访问、设备）…」或开始菜单「AgentsHost → 主机设置」里可以看连接状态、改设置、测试、重新核对证书。批量部署时可以用命令行：

```powershell
.\Install-AgentsHost.ps1 -Quiet -RelayServer 203.0.113.8 -RelayPort 18900 -RelayKey '<转发密钥>' -RelayName '家里台式机'
# 或者
msiexec /i agents-host-1.10.0-windows-x64.msi /qn RELAYSERVER=203.0.113.8 RELAYPORT=18900 RELAYKEY=<转发密钥> RELAYNAME=家里台式机
```

安装向导写入的设置只在第一次（以及之后再用不同的值安装时）生效；在「主机设置」里改过的值会写回去，升级时向导里看到的就是正在用的值。

## 三、客户端连接

1. 在电脑上安装 AgentsHost 并开启转发，所有电脑填写同一套转发地址、端口、密钥和证书指纹。每台单独安装，主机密钥与自动编号由本机生成。
2. 在 Windows 托盘选「获取配对码」，或在 Ubuntu 运行 `agents-host pair`。配对码 5 分钟内有效，只能用一次。
3. App 选「经转发服务器」，首次填写地址、端口、转发密钥，核对证书指纹。输入目标电脑的 6 位配对码，选择「按配对码连接」。再次添加电脑时会自动带入已经验证的服务器。已配对电脑可从历史连接直接登录。
4. [网页端](WEB_ACCESS.md)在首次使用的浏览器中输入同一转发密钥和配对码，后续可以按码连接另一台电脑，也可从已配对列表选择。不同浏览器分别授权。
5. 自动匹配需要 1.20 及以上的主机和转发服务。旧主机在 App 中留空配对码，点击「查找主机」，选定后再输入配对码。网页点「选择已配对或旧版主机」。多台主机的有效码发生冲突时，在目标电脑重新取码。

外部播放器打不开经转发的媒体链接（它们没有转发密钥，也不认自签证书），这种文件请先下载到本机再打开。

## 安全

- 服务器证书是自签的：主机和客户端都按 SHA-256 指纹固定信任。指纹变了会拒绝连接并提示，只有你确认服务器重装过、换了证书时才重新核对。
- 转发密钥保护转发服务本身：没有密钥列不出主机，也碰不到任何主机。连续输错的来源 IP 会被暂时拒绝。
- 每台主机第一次登记时把主机编号和它自己的主机密钥绑定，别的电脑冒用不了这个编号。
- 转发服务器能看到经过它的内容（TLS 在服务器上解开再转给主机），所以请用你自己掌控的服务器。主机这边的配对码、设备令牌校验不变；主机设置页、成员工具接口 `/mcp` 和「打开文件所在位置」只接受本机请求，经转发来的一律拒绝。
- 丢了手机：在那台主机的「主机设置 → 已配对的设备」里移除它；怀疑转发密钥泄露：在服务器上运行 `agents_relay.py rotate-key` 并重启服务，再把新密钥填到各台主机和客户端。

## 维护命令（服务器上）

| 命令 | 作用 |
| --- | --- |
| `agents_relay.py info` | 端口、转发密钥、证书指纹 |
| `agents_relay.py hosts` | 登记过的主机（编号、名字、版本、最后在线时间） |
| `agents_relay.py forget <主机编号>` | 移除一台（例如重装系统后换了身份的电脑），之后 `systemctl restart agents-relay` |
| `agents_relay.py forget <主机编号> --require-setup` | 先停转发服务，再移除该电脑并阻止旧配置自动重登，完成后启动服务。原电脑要用 1.20 及以上版本，在主机设置中填一个新的主机 ID 并保存。 |
| `agents_relay.py rotate-key` | 换转发密钥，之后重启服务 |
| `agents_relay.py install --port 18900` | 安装或升级（配置、密钥、证书和主机登记都保留） |
| `agents_relay.py publish --version X.Y.Z 安装包...` | 发布新版本，客户端「检查更新」从这里下载（见下节） |
| `agents_relay.py uninstall [--purge]` | 停止并移除服务；加 `--purge` 同时删除数据 |
| `journalctl -u agents-relay -f` | 实时日志：主机上线、离线 |

## 发布新版本（检查更新）

1.20 起，主机设置页里的「下载更新」会按当前系统下载主机安装包并核对文件大小和 SHA-256。Ubuntu Server 可用 `agents-host check-update --download` 下载到当前目录。

AgentsHost 1.14 起也可主动查询主机安装包。Windows 使用托盘菜单或本机设置页的「检查主机更新」，Ubuntu 使用 `agents-host check-update`。两端按文件名区分主机 MSI、主机 DEB 和客户端安装包，独立比较主机版本。转发服务器缺少本平台的安装包时查询 GitHub，证书指纹变化时会提示核对。

转发服务器同时是客户端的更新服务器：版本清单和安装包放在数据目录的 `updates/` 里，客户端在「设置 › 更新」检查、下载并安装（安卓打开系统安装程序，Windows 优先选择独立的客户端 MSI，Ubuntu 优先选择客户端 DEB，主机安装包单独提供）。

```bash
sudo python3 /opt/agents-relay/agents_relay.py publish --version 1.20.1 --notes "Windows 独立安装包与 Ubuntu 桌面管理" agents-1.20.1-android.apk agents-1.20.1-windows-x64.zip agents-client-1.20.1-windows-x64.msi agents-client_1.20.1_amd64.deb agents-1.20.1-linux-x64.tar.gz agents-host-1.20.1-windows-x64.msi agents-host_1.20.1_amd64.deb
```

- 发布后只保留这一版的安装包，旧的自动删掉；`--notes-file` 可以从文件读说明（每行一条）。
- 地址是 `https://服务器:端口/updates/v1/latest.json` 和 `/updates/v1/files/<文件名>`：公开只读，不需要转发密钥；下载支持 `Range` 断点续传，清单里有每个文件的大小和 SHA-256，客户端下载后核对。
- 客户端去哪里检查：设置里手动填的 → 当前主机告诉的（主机连着转发服务器时，`bootstrap` 里的 `updates`）→ 经转发连着的那台服务器 → 历史连接里的转发服务器。证书都按指纹固定。

## 排查

| 现象 | 原因与处理 |
| --- | --- |
| 主机设置里显示「转发密钥不对」 | 和 `agents_relay.py info` 核对，注意不要多复制空格 |
| 「连接转发服务器超时」或「拒绝连接」 | 服务没在运行（`systemctl status agents-relay`），或云安全组没放行端口 |
| 「这个主机编号已经绑定到另一台电脑」 | 这台电脑的主机身份变了（例如删过数据目录）：在服务器上 `forget` 旧编号后重启服务 |
| 「证书指纹和记住的不一致」 | 服务器重装或换了证书时点「重新核对证书」；否则先别继续 |
| 客户端列表里主机显示离线 | 那台电脑的主机没启动，或在「主机设置」里没开启转发 |
| 客户端提示「配对已失效」 | 这台设备在那台主机上被移除了：重新获取配对码 |

## 协议（开发者）

全部走同一个 TLS 端口。

- 1.20 主机经控制连接发送短期配对码的 HMAC 和剩余有效时间。转发服务仅在内存中保留在线主机的匹配信息。客户端携带转发密钥向 `POST /relay/v1/resolve` 发送 `X-Relay-Pair-Code` 请求头，取得唯一匹配的主机编号，再由目标主机校验并消费配对码。

- 主机控制连接：`GET /relay/v1/agent`，`Upgrade: agents-relay`，请求头 `X-Relay-Key`、`X-Relay-Host-Id`、`X-Relay-Host-Secret`、`X-Relay-Host-Name`（URL 编码）、`X-Relay-Host-Version`。之后是按行的 JSON：主机每 20 秒发 `{"t":"ping"}`，服务器回 `{"t":"pong"}`；客户端在等连接时服务器发 `{"t":"need","n":k}`。
- 主机数据连接：`GET /relay/v1/data`，`Upgrade: agents-relay-data`。空闲时服务器每 25 秒发一个字节 `0x00`；分配给客户端时先发 `0x01`，之后是原样的 HTTP/1.1 字节流，主机把它接到自己的 `127.0.0.1:<端口>`。
- 客户端：`GET /relay/v1/hosts` 返回 `{"relay":{"version","protocol"},"hosts":[{"id","name","version","online","lastSeen"}]}`；`/h/<主机编号>/<路径>` 去掉前缀后转给主机（请求逐个解析，保持连接时可以交替访问不同主机，WebSocket 升级后原样双向转发）。转发时 `Host` 改成 `relay.invalid`，去掉 `X-Relay-Key`，加上 `X-Forwarded-For` 和 `X-Forwarded-Proto: https`。
- 错误统一是 JSON `{"error","code","details"}`：`relay_key`（401）、`host_offline`（503）、`host_unknown`（404）、`host_busy`（503）、`host_identity`（409）。
