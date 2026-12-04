# singbox-netlayer

**Windows 上的「干净网络层」模板：sing-box TUN 全局接管 + 国内 IP 白名单直连 + 国外域名走隧道内 DoH + 主备自动回退 + 抗 DPI 硬化 + 一键验证/回滚。**

A Windows-focused network-layer template built on [sing-box](https://github.com/SagerNet/sing-box): TUN takeover, China-IP whitelist (fail-closed), DoH-over-tunnel for foreign domains, TLS-fragment/uTLS hardening, urltest failover, and a verification/rollback script pair.

> 这个仓库**不提供任何节点、订阅或服务器**，作者不运营任何代理服务。它只做一件事：把「流量该走隧道还是直连」这件事配清楚，教你验证它真的生效了，并在客户端侧做有限的抗 DPI 处理。你需要自备出口——自建 VPS、机场订阅、或者本机加速器/代理软件提供的 SOCKS/HTTP 端口。

---

## 它解决什么问题

大多数人的代理配置只有两种：全局（所有流量都绕一圈，国内网站变慢、部分服务风控）或者规则（靠域名列表分流，IP 直连的连接、DNS 请求仍可能裸奔）。

这个模板把边界说清楚：

| 问题 | 这个模板的做法 |
|---|---|
| 哪些流量该直连 | **按 IP 白名单**：只有 APNIC 注册在中国大陆的 CIDR 直连，其余**全部**进隧道（fail-closed，漏判的代价是多走代理，而不是暴露真实 IP） |
| 域名解析会不会泄露 | 国外域名走**隧道内的 DoH**（1.1.1.1，经代理），国内域名走 223.5.5.5；UDP/53 一律被 TUN 劫持，不会真的发往公网 DNS |
| 主节点挂了怎么办 | `urltest` 主备组 + 宽容差：默认钉在主节点，主节点不可用才切备用，恢复后自动切回 |
| 握手会不会被简单 DPI 认出来 | 默认开 `tls.record_fragment`（拆分 ClientHello）+ uTLS 指纹；REALITY / hysteria2 混淆按需开（需服务端支持） |
| 怎么确认真的生效 | `scripts/verify.ps1` 输出一份可核对的清单：出口 IP、分流抽样、DNS、IPv6、UDP（可选） |
| 配坏了怎么回 | `scripts/apply.ps1` 自带备份、`sing-box check` 预检、失败自动回滚 |

## 特性

- **TUN 全局接管**：新装的程序不用改代理设置，也不依赖系统代理（避免「系统代理没开就漏」）。
- **白名单（默认）/ 黑名单（兼容）两种模式**：白名单用 APNIC 每日数据生成；黑名单用社区 `geoip-cn` 规则集。
- **DNS 分流 + 劫持**：国外 `remote-doh` 走隧道，国内明文 DNS；`protocol=dns → hijack-dns` 堵住应用自带 DNS 的旁路。
- **主备回退**：`urltest` 有序优先（主在前 + tolerance），不是「谁快用谁」。
- **抗 DPI 硬化**：TLS 记录分片、uTLS 指纹、可选 REALITY / hysteria2 salamander 混淆；边界与验证详见 [docs/抗DPI.md](docs/抗DPI.md)。
- **内网与校园门户直连**：`ip_is_private` 一律直连；`-CampusExclude` 把认证门户/内网 CIDR 也放直连，登录页不会被 TUN 抢走。
- **一键验证 / 回滚**：四类检查（出口、分流、DNS、IPv6/UDP）＋ 自动回滚。
- **不收集任何数据**：纯本地配置与脚本，没有遥测。

## 快速开始（Windows 10/11）

需要：**管理员权限**、能访问 GitHub / wintun.net（或提前离线下载安装包）。

```powershell
# 0) 以管理员身份打开 PowerShell，进入本目录
cd .\singbox-netlayer

# 1) 下载并安装 sing-box / wintun / nssm 到 C:\ProgramData\netlayer
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1

# 2) 生成配置（按提示填写你自己的节点信息）
powershell -ExecutionPolicy Bypass -File .\scripts\make-config.ps1

# 3) 生成中国大陆 IP 白名单规则集
powershell -ExecutionPolicy Bypass -File .\scripts\build-whitelist.ps1

# 4) 应用（自动预检 → 重启服务 → 验证 → 失败回滚）
powershell -ExecutionPolicy Bypass -File .\scripts\apply.ps1

# 5) 随时手动体检
powershell -ExecutionPolicy Bypass -File .\scripts\verify.ps1
```

`make-config.ps1` 会问：协议、服务器、端口、密码/UUID、SNI、是否有备用节点、分流模式。它会把**代理服务器 IP** 自动写进 `route_exclude_address`（否则 sing-box 拨号自己的节点会被路由回 TUN，形成环）。

抗 DPI 相关开关（默认全开，可关）：

```powershell
-Fragment false                  # 关掉 TLS 记录分片（-File 方式调用时写字符串 false）
-Fingerprint ''                  # 关掉 uTLS 指纹
-ObfsPassword 'xxx'              # hysteria2 salamander 混淆（服务端也要开）
-CampusExclude "10.0.0.0/8,202.115.0.0/16,portal.example.edu.cn"   # 校园门户/内网直连
```

## 支持的出口类型

| 类型 | 参数 | 说明 |
|---|---|---|
| `anytls` | server / port / password / sni | 本项目默认演示类型；支持 record_fragment + uTLS |
| `hysteria2` | server / port / password / sni（可选 obfs） | QUIC，抗丢包；支持 record_fragment + salamander 混淆 |
| `vless` | server / port / uuid / flow / sni / reality 公钥+shortId | VLESS + REALITY；支持 record_fragment + uTLS + multiplex |
| `trojan` | server / port / password / sni | 经典 TLS 伪装；支持 record_fragment + multiplex |
| `shadowsocks` | server / port / method / password | 轻量 |
| `socks` | 本机或局域网 SOCKS5 地址 | **给本机加速器/代理软件当上游** |
| `http` | 本机或局域网 HTTP 代理地址 | 同上 |

`socks` / `http` 很适合「已经买了加速器，但它只给了一个本地端口」的情况。注意看 [docs/常见问题.md](docs/常见问题.md#本机-sockshttp-上游形成环路) 里的环路说明。

## 抗 DPI 到什么程度

默认配置做的：

- `tls.record_fragment = true`：把 TLS ClientHello 拆成多个 TCP 段，针对「按 SNI 字符串匹配」的简单 DPI；
- uTLS 指纹（anytls / vless）：握手特征接近 Chrome/Firefox；
- 国外域名只走隧道内 DoH，不存在「DNS 明文泄露你看过什么」；
- 没有全局 IPv6 时不存在 IPv6 绕过路径。

做不到的：SNI 在没有 ECH 时仍是明文；统计型流量识别、终端监控、重组型 DPI、以及「你在连代理节点」这个事实本身，客户端侧都改不了。REALITY / hysteria2 混淆更强，但需要服务端配置。

完整说明、实测字段和验证方法见 **[docs/抗DPI.md](docs/抗DPI.md)**。

## 验证清单

`verify.ps1` 会逐项打印 `[PASS]` / `[FAIL]` / `[WARN]`，示例：

```
  [PASS] 服务 netlayer 正在运行
  [PASS] sing-box 进程存在（1 个）
  [PASS] TUN 网卡：singbox（172.19.0.1）
  [PASS] 隧道出口 IP：203.0.113.7
         出口信息：203.0.113.7 / Los Angeles / US / AS64500 Example Transit
  [PASS] 本地代理端口 1082 出口一致（203.0.113.7）
  [PASS] 国内网站可访问（百度 http_code=200，remote_ip=157.148.69.186）
  [PASS] 外国 IP 走隧道（1.1.1.1 -> singbox）
  [PASS] 国内 IP 直连（157.148.69.151 -> WLAN）
  [PASS] DNS 解析 api.anthropic.com -> 160.79.104.10
  [PASS] DNS 解析 www.baidu.com -> 157.148.69.186
  [PASS] 没有全局 IPv6 地址（无 IPv6 泄露面）
```

加 `-Deep` 会再发一个 STUN（UDP）探测：映射地址等于隧道出口才说明 UDP 也进了隧道。

判定标准（脚本里硬编码的就是这些）：

- 服务在跑、TUN 网卡存在；
- 直连出口与本地代理端口出口一致；
- 国内网站 HTTP 200，且国内出口不等于隧道出口；
- 外国目标 IP 必须命中 TUN 网卡，国内目标 IP 必须**不**命中；
- 国外与国内域名都能解析；
- 没有全局 IPv6（有的话给 WARN：要么关 IPv6，要么 `make-config.ps1 -EnableIPv6`）；
- `-Deep` 时 STUN 映射地址应等于隧道出口。

## 目录结构

```
singbox-netlayer/
├─ README.md
├─ LICENSE
├─ config/
│  ├─ base.json              # 配置骨架（由 make-config.ps1 填充）
│  └─ outbound-templates.json# 各种协议的出站片段（含抗 DPI 字段）
├─ scripts/
│  ├─ install.ps1            # 下载 sing-box/wintun/nssm 到 ProgramData
│  ├─ make-config.ps1        # 交互式生成 config.json（含分片/指纹/混淆/校园排除）
│  ├─ build-whitelist.ps1    # APNIC → CN CIDR → cn-whitelist.srs
│  ├─ apply.ps1              # 预检→备份→重启→验证→失败回滚
│  ├─ verify.ps1             # 只读体检（支持 -Deep UDP 测试）
│  └─ uninstall.ps1          # 停服务、删服务、可选删目录
└─ docs/
   ├─ 设计说明.md             # 每个字段为什么这么配
   ├─ 常见问题.md             # 环路、冲突、编码、权限等坑
   ├─ 抗DPI.md                # 抗 DPI 能做什么、不能做什么（实测字段）
   └─ 校园网与合规.md          # 隧道能做到什么、做不到什么、认证边界
```

## 已知冲突与局限

- **和本机其它 TUN 类软件冲突**：Clash/加速器如果也开 TUN，会互相抢路由。同一个出口只保留一层 TUN，其它软件换成 SOCKS/HTTP 端口接进来。
- **WSL2 / Docker / VMware**：默认走各自虚拟网卡，不会自动进隧道；需要时用 `.wslconfig` 的 mirrored 网络、或给容器指定代理。
- **UDP 不保证全通**：部分节点不转发 UDP；`verify.ps1 -Deep` 会告诉你。
- **IPv6**：如果运营商给了公网 IPv6，必须把它也纳入 TUN（或关闭 IPv6），否则 IPv6 直连会绕过隧道。脚本会检测并提示。
- **应用层指纹**：隧道只保护「内容与目标域名」，不改变 TLS 指纹、流量时序、连接行为。任何声称「完全不可检测」的说法都不成立。
- **需要管理员权限**：创建 TUN 网卡、改路由表都要提权。
- **同一出口被多人共用**：出口 IP 是共享的，站点侧可能把你们当成同一个人；需要独立身份时换独立出口。

## 合规与免责

- 本项目只包含配置文件与本地脚本，**不提供任何网络服务**，也不绕过任何网络的**认证、计费或访问控制**（不涉及 MAC 克隆、账号共享、802.1X 伪造、门户劫持等）。使用前请确认你已获得该网络的正常接入权限。
- 抗 DPI 是通用流量保护技术，但在某些网络（校园网、公司网、部分国家/地区）可能受使用条款或当地法律限制。**请自行确认合规性**，风险自负。
- 详见 [docs/校园网与合规.md](docs/校园网与合规.md) 与 [docs/抗DPI.md](docs/抗DPI.md)。

## 许可

脚本与文档：MIT。sing-box 本体为 GPL-3.0-or-later，本项目不打包其二进制，安装时从官方 Release 下载，遵循其许可证。
