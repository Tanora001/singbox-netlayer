# 抗 DPI：能做什么、不能做什么

这份文档只讲可验证的事实。所有字段都在 **sing-box 1.13.12 (windows/amd64)** 上用 `sing-box check` 验过，写进来的才是可用的；没验过的不写。

## 先搞清楚 DPI 到底在看什么

学校/公司的出口设备通常做这几类判断，难度依次上升：

| 层次 | 看什么 | 典型手段 |
|---|---|---|
| 1 | 目标 IP / 端口 | IP 黑名单、只放行 80/443 |
| 2 | 明文 DNS 查询 | DNS 劫持、污染、记录你查过哪些域名 |
| 3 | TLS 握手里的 **SNI**、证书 CN、ALPN | 按 SNI 字符串匹配（最常见），命中就 RST |
| 4 | 协议特征 | 识别 Shadowsocks/VMess 等协议的固定头部、握手长度、随机数分布 |
| 5 | 流量统计特征 | 包长分布、上下行比例、连接时长与频率、TLS-in-TLS 的熵 |
| 6 | 终端侧 | 校园网客户端、准入软件、证书安装、进程/端口扫描 |

本项目能影响 2、3、4 的一部分，**改变不了 5、6**，也改变不了「你连了一个境外 IP:端口」这个事实。

## 已实现的三项（客户端侧）

### 1. TLS 记录分片 `tls.record_fragment`

把 ClientHello 拆进多个 TCP 段。对第 3 层那种「在单个包里找 `SNI=xxx`」的匹配器有效——它拼不出完整的握手。

```json
"tls": { "enabled": true, "server_name": "example.com", "record_fragment": true }
```

- 实测支持：anytls、hysteria2、trojan、vless（含 reality）。
- `make-config.ps1` 默认开启，`-Fragment false` 关闭（用 `-File` 方式调用时参数都是字符串，所以写 `false` 而不是 `$false`）。
- 旧写法 `tls.fragment` + `tls.fragment_fallback_delay` 仍被接受，但新配置用 `record_fragment`。
- 代价：握手多几个包，建连慢几毫秒；极少数老旧中间件会不认，表现为连不上——关掉即可。

### 2. uTLS 指纹 `tls.utls.fingerprint`

让 TLS 握手（扩展顺序、GREASE、密文套件）接近真实浏览器，降低第 4 层的特征匹配率。

```json
"tls": { "utls": { "enabled": true, "fingerprint": "chrome" } }
```

- 实测：anytls、vless 可用。hysteria2 走 QUIC、trojan 用 Go 原生 TLS，**不要加**（加了 `sing-box check` 会报错）。
- `make-config.ps1` 的 `-Fingerprint chrome|firefox|safari|ios|android`；传空字符串关闭。
- 注意：指纹只改「握手长什么样」，改不了 TLS 应用数据本身的流量形状。

### 3. REALITY / hysteria2 混淆（需要服务端配合）

这两项才是对付第 3、4 层的主力，但**不是客户端单方面能开的**：

- **VLESS + REALITY**：握手直接转发到真实网站，主动探测拿不到代理证据。需要服务端有 REALITY 配置和一对 X25519 密钥。
  - `public_key` 必须是 **URL-safe base64**（`-` `_`，结尾不带 `=`）。标准 base64 会报
    `decode public_key: illegal base64 data at input byte N`。`make-config.ps1` 会自动转换并提示。
- **hysteria2 + salamander 混淆**：对 QUIC 载荷做一层随机化。需要服务端 `obfs` 配置同密码。
  - `make-config.ps1 -ObfsPassword xxx`，或手写 `"obfs": {"type": "salamander", "password": "..."}`。
  - 代价：QUIC/UDP 在部分校园网被整体限速或封禁，这时候反而不如 TCP 协议。

## 配置里已经默认做过的

- **国外域名的 DNS 走隧道内 DoH**（`remote-doh`，detour 指向代理组），不经校园 DNS；`protocol=dns → hijack-dns` 让应用自带的 DNS 也进隧道。这挡的是第 2 层。
- **没有全局 IPv6 泄露**：`verify.ps1` 会检查；没有全局 IPv6 就没有「IPv6 绕过隧道」这条路径。
- **失败即断网（fail-closed）**：节点不可用时国外流量直接失败，不会掉回直连。

## 做不到的（别信任何「完全隐身」的说法）

- **SNI 仍是明文**：没有 ECH，TLS 1.3 的 SNI 依然可读。分片只是让它不那么容易被简单匹配器抓到，重组型 DPI 照样能拼出来。
- **TLS-in-TLS 特征**：隧道本身的流量是「一条长连接里跑很多 TLS」，统计上比较显眼。
- **包长/时序/连接模式**：第 5 层的机器学习/统计识别，客户端侧改不了。
- **终端监控**：学校发的客户端、准入软件、装进系统的证书，能看到 TUN 层面之外的东西。
- **主动探测**：只有 REALITY 这类方案能较好应对；anytls/trojan 在主动探测下的表现取决于服务端实现。
- **「你在用代理」这个事实**：出口设备永远看得到你连了同一个境外 IP 和端口。想降低关注度，只能换更常见的端口（443）、更规律的用量，而不是靠配置。

## 怎么验证有没有用

客户端侧没法直接断言「DPI 没识别出来」，只能端到端试：

1. 在校园网里 `powershell -File scripts\verify.ps1 -Deep`，先确认隧道本身是通的。
2. 访问一个平时会被拦的站点，对比开/关 `-Fragment` 的结果（有些学校只在特定域名上做 SNI 匹配，换不换分片差别很明显）。
3. 看 `%ProgramData%\netlayer\logs\sing-box.log`：如果反复出现 `connection reset` / `timeout` 而节点本身正常，通常是对面在干扰。
4. 有条件的话在服务端抓包，对比开/关分片时 ClientHello 的 TCP 分段数。

## 认证与计费：本项目不做

「防住学校的认证体系」和「抗 DPI」是两件事：

- 抗 DPI 是**让自己发出的流量不被内容识别**——通用隐私技术。
- 绕过认证/计费是**在没有授权的情况下使用网络服务**——MAC 克隆、账号共享、伪造 802.1X、改计费报文、劫持门户会话，这些属于未授权访问/盗用服务，违反校园网 AUP，在很多地区还可能触碰法律。

所以本仓库**不提供、也不会加**任何绕过认证、绕过计费、伪造设备身份、对抗准入客户端的功能。能做的是「共存」：

- 用 `make-config.ps1 -CampusExclude "10.0.0.0/8,202.115.0.0/16,portal.example.edu.cn"` 把认证门户和内网网段放进直连排除表，保证登录页、内网服务不被 TUN 抢走；
- 校园网要求认证时照常认证，隧道只在认证之后承载你自己的流量；
- 需要校外访问学术资源时，优先用学校提供的 VPN / CARSI / 图书馆代理——这些是官方通道，不存在合规问题。

如果你的目的是「让校园网以为我在用国内网络」——那不是网络层能解决的问题，也不是这个仓库的目标。

## 一句话总结

`record_fragment` + uTLS 能提高「按 SNI/握手特征做匹配」这类 DPI 的成本；REALITY 和 hysteria2 混淆更强但需要服务端；统计型 DPI、终端监控和认证体系，这层管不了，也不该由它来管。
