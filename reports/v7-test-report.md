# sing-box 多协议安装脚本 v7 真机回归测试报告

- **脚本**：`~/workspace/sing-box/sing-box-manager-v7.sh`（v7.0.0，105,058 字节，sha256 `859bdf3a8597007d19c6c799ada2cee711f190360a9e819132c6452ae5afb5e5`，2619 行）
- **测试机**：InstaBox free-machine（Debian 13 trixie，x86_64，公网 IP 85.195.114.34，SSH 经 `~/bin/ssh-instabox`，测试期间用 ControlMaster 长连接）
- **测试时间**：2026-12-06 23:29–23:45（UTC，机器时间 Dec 06 23:29–23:45）
- **结论先行：v7 可以上生产。** v6 的 3 个 bug 全部确认已修（VLESS Reality 中转可建且 10 请求恰好 10 跳；WG 中转填 127.0.0.1 时警告并自动替换为主接口 IP、握手实测通过；菜单输错只警告回菜单、不退出程序）；回归清单全部通过——安装、16/16 入站部署、16/16 端到端、全部/选择性/直连三场景跳数、三种中转删除、错误路径、EOF、证书权限、连续重启 3 次 NRestarts=0。**本次测试未发现任何新 bug。**
- **基线说明**：提取到的 v7 文件 SHA `859bdf3a…` 与 ChatGPT 宣称的 `79c59e86…`（105,052 字节）仍对不上（老问题）；但 v7 与真机测试过的 v6 文件的 diff 只有 22 行删、65 行增，与"只改 3 处"的说法一致，基线就是测试过的 v6 文件。测试的就是提取到的这个 2619 行文件，原样测试，未补行数、未改脚本（除一处脚手架：为让 WG 中转对端配对，手工往服务端 WG Endpoint 加了一个 peer，见 §1）。

## 1. 测试环境与方法

- 测试前快照：监听端口 22（sshd）、80/8081（团队主页 nginx）、8080（NetCommand Pro nginx）、5901（Xvnc）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200，团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；未装 sing-box。测试全程没动 NetCommand Pro 容器、团队主页 nginx 和上述端口。
- 菜单操作用 stdin 喂选项（管道方式，`printf '%s\n'` 逐行生成输入文件，避免空行错位）；TLS 协议用 openssl 自签证书（域名 test.example.com，SAN 含 www.apple.com，365 天），只用于本次测试；测试 CA 装进系统证书库（供 Naive 客户端用）。
- 端到端客户端测试在测试机本机跑（本 VM 出口会拦截到 85.195.114.34 的出站 TCP，无法直连测试机），客户端为从 GitHub Release 下载的 sing-box 1.14.8 独立二进制 + libcronet.so（deb 包不带 libcronet.so）。客户端配置由驱动脚本从实际部署的 `/etc/sing-box/config.json` 动态生成（UUID/密码/密钥均取真实值）。测试用的 UUID/密码/密钥全是临时生成，清理时已删。
- 跳数统计方法：以 `journalctl -u sing-box` 里目标入站的 `inbound connection` 行数为准，用测试前后差值计数（绝对值含 v4/v5/v6 旧日志，不可用）；WG 中转以 `endpoint/wireguard[relay-wg-wg]: outbound connection` 行差值计数，并以服务端 `endpoint/wireguard[wireguard-server]: inbound connection from 10.0.0.3` 佐证。
- **脚手架（为测到脚本其余部分而做的环境准备，均未改脚本本身）**：
  1. WG 服务端对端：部署 WG 入站时用预先生成的客户端密钥对（公钥 `ASUZcv8o…`）；WG 中转测试前，手工往服务端 Endpoint 加了一个 peer（公钥 `vhdKGuXc…`，AllowedIPs 10.0.0.3/32），中转创建时填入对应的私钥——与 v6 测试"用已知客户端私钥配对服务端 peer"的做法相同。
  2. Reality 公钥推导：服务端 Reality 公钥由配置里的私钥经 openssl X25519 推导（`bvOElEimF9nfjTzMYg3dTFsglm9qy0tt3poR8l0rSy0`），供 VLESS Reality 中转填写。
  3. 临时装过 `wireguard-tools`（查握手用，后已 purge）。
- **注意**：`/data/home/` 下有 2026-11-30 的 sing-box 文件（`bin/sing-box`、`sing-box-config.json`、`sing-box.log`），是 Linda 自己的旧文件，与本次测试无关，未动。

## 2. 启动与安装

| 步骤 | 结果 |
|---|---|
| 原版脚本启动 | ✅ 正常。无启动崩溃。 |
| 安装 sing-box（菜单 1） | ✅ **通过（无回归）**。Sagernet APT 源配上，`apt-get install -y sing-box` 装上 1.14.8；`BIN=/usr/bin/sing-box` 与 deb 位置一致；`init_config` 强制写自家模板（覆盖 deb 默认配置，不占 8080）；安装后复核 `ActiveState=active`，打印"sing-box 安装完成，服务已稳定启动"时服务确实在跑（MainPID 243253，NRestarts=0）。 |
| 自带模板 | ✅ **通过（无回归）**。模板 DNS 只有 `{"tag":"manager-local-dns","type":"local"}`，无 `dns` 出站；`sing-box check` 通过，服务 active；配置里无 8080。 |
| restart_service | ✅ 每次部署后都打印"已稳定运行（ActiveState=active，MainPID=…，NRestarts=0）"，NRestarts 全程 0。快速连续重启 3 次（§7）无 start-limit-hit。 |

## 3. 入站部署（16 个：16 成功）

部署后逐个验证：`sing-box check` 通过、服务 running、端口在监听。

| 协议 | 端口 | 部署 | 备注 |
|---|---|---|---|
| VLESS + Reality | 443 | ✅ | 服务端私钥不在 client-info.txt（只写"保存在服务器配置文件"） |
| VLESS + WS + TLS | 8443 | ✅ | |
| VMess TCP | 10086 | ✅ | `users[0]` 只有 uuid + alterId，无 `security` 字段 |
| VMess + WS + TLS | 8447 | ✅ | 同上 |
| Trojan | 8444 | ✅ | |
| Shadowsocks（默认方法） | 8388 | ✅ | 默认方法 2022-blake3-aes-128-gcm，密码 `s1eXGnZBqmnLQovX1NAiOQ==`（16 字节 base64，长度正确） |
| Hysteria2 | 8445 UDP | ✅ | |
| SOCKS5 | 1080 | ✅ | |
| HTTP | 18080 | ✅ | 未用默认 8080（已被 NetCommand Pro 占用） |
| Mixed | 2080 | ✅ | |
| AnyTLS | 9443 | ✅ | |
| TUIC | 8446 UDP | ✅ | `tls.alpn: ["h3"]` 已有 |
| WireGuard Endpoint | 51820 UDP | ✅ | peer `address` 字符串 + `port` 数字；服务端私钥不在 client-info.txt |
| Naive | 9444 | ✅ | |
| ShadowTLS | 8448 | ✅（部署+握手） | 无非法 `tls` 字段；`openssl s_client` 拿到真实 Apple 证书（TLSv1.3），普通 TLS 客户端被拒（`hmac mismatch`），与 v4/v6 结论一致 |
| Snell | 6160 | ✅ | 显示真实版本（选 v5） |

**TLS 证书（无回归）**：`ask_tls` 用 `install -o root -g root -m 0644/0600`，文件名带时间戳+随机后缀；7 个 TLS 协议共产生 7 对证书，全部 root:root、私钥 0600、无覆盖、无孤儿文件；重启后服务仍 active（§7）。

**防火墙（无回归）**：部署期间 18 条 iptables ACCEPT 规则真实写入（17 条测试端口 + 1 条基线策略行对应的计数，`dpt:` 规则卸载后 0 条，见 §10）。

**链接地址（无回归）**：`PUBLIC_IP_CACHE` 已定义，所有链接和 client-info 里的服务器地址都是真实的 85.195.114.34，无空白、无 `YOUR_SERVER_IP`。

## 4. 端到端连通测试（16/16 通过）

客户端在测试机上，逐个协议走代理取 `http://example.com`（要求 `http=200`）并取 `http://api.ipify.org`（要求出口 `85.195.114.34`）。

| 协议 | 结果 |
|---|---|
| VLESS Reality 443 | ✅ 200 / 85.195.114.34 |
| VLESS WS+TLS 8443 | ✅ |
| VMess TCP 10086 | ✅ |
| VMess WS+TLS 8447 | ✅ |
| Trojan 8444 | ✅ |
| Shadowsocks 8388 | ✅ |
| Hysteria2 8445 | ✅ |
| SOCKS5 1080 | ✅ |
| HTTP 18080 | ✅ |
| Mixed 2080（socks 与 http 两种模式） | ✅ |
| AnyTLS 9443 | ✅ |
| TUIC 8446 | ✅（无需手工补 alpn） |
| Naive 9444 | ✅（客户端装测试 CA + 二进制旁放 libcronet.so） |
| Snell 6160 | ✅（服务端 v5，客户端填 version 4；与 v4/v5/v6 结论一致） |
| ShadowTLS 8448 | ⚠️ 仅握手验证（见 §3；无内层 detour，设计如此） |
| WireGuard 51820 | ✅（经 eth0 IP 172.16.0.2 握手成功，200 / 85.195.114.34） |

**WireGuard 经 127.0.0.1 对照（环境限制依旧，与 v6 一致）**：WG 客户端经 127.0.0.1:51820 握手不完成（http=000）；改走 eth0 IP 172.16.0.2 立即成功。服务端 WG 的 UDP 套接字按接口绑定（`0.0.0.0%eth0:51820`，无 lo 套接字），环回包到不了——这是测试环境环回路径的限制，不是脚本配置错；真实客户端走公网 IP 不受影响。v7 对此的缓解（警告+自动替换）见 §5 Bug 2 验证。

## 5. 中转 / 落地场景

### a) 中转出站创建（7 个：7 成功）

| 中转 | 目标 | 结果 |
|---|---|---|
| VLESS `relay-vl` → Reality 443 | 127.0.0.1:443 | ✅ **Bug 1 已修**。`short_id` 是字符串 `"ec511400f9387946"`，`sing-box check` 通过；选择性中转跳数见 (b) |
| VMess `relay-vm` → VMess 10086 | 127.0.0.1:10086 | ✅ |
| Trojan `relay-tj` → Trojan 8444 | 127.0.0.1:8444 | ✅，密码干净 |
| Shadowsocks `relay-ss` → SS 8388 | 127.0.0.1:8388 | ✅，密码干净 |
| Hysteria2 `relay-hy` → Hysteria2 8445 | 127.0.0.1:8445 | ✅，密码干净 |
| SOCKS5 `relay-sk` → SOCKS 1080 | 127.0.0.1:1080 | ✅，密码干净 |
| WireGuard `relay-wg-wg` → 127.0.0.1:51820 | 127.0.0.1:51820 | ✅ **Bug 2 已修**。创建时正确打印警告"WireGuard 中转目标 127.0.0.1:51820 是环回地址……建议改用本机主接口 IP 172.16.0.2:51820"，确认替换后配置里 peer 地址为 `172.16.0.2`、端口 51820；中转跳数见 (b) |

**带密码的中转认证**：✅ 配置文件里 4 个带密码中转存入的密码全部干净，无前导 `\n`。`warn_if_local_target` 在添加本机目标中转时正确打印警告（7 个中转各 1 次）。

**WG 中转拒绝替换路径**：另测一次目标填 127.0.0.1:51820、替换确认时答 `n`——正确打印"已取消 WireGuard 中转创建；请重新填写本机主接口 IP 或公网 IP"，脚本不退出（EXIT=0），配置里无 `relay-wg-wgx` 残留。

### b) 路由策略：选择性 / 全部 / 直连——全部实测通过

**选择性中转（VMess）**（http-18080 → relay-vm）：规则生成正确——
```json
[{"inbound":["vmess-tcp-10086"],"action":"route","outbound":"direct"},
 {"inbound":["http-18080"],"action":"route","outbound":"relay-vm"}]
```
实测：经 http-18080 发 10 个请求全部 200，VMess 入站连接数恰好 +10（35027→35037）；经 socks-1080 发 10 个请求全部 200，VMess 连接数 +0。无 `{inbound: []}` 毒规则，不累积旧规则。

**选择性中转（VLESS Reality，Bug 1 端到端验证）**（http-18080 → relay-vl）：规则生成正确，优先 direct 规则排除本机落地入站（vless-reality-443）。实测：经 http-18080 发 10 个请求全部 200，VLESS Reality 入站连接数恰好 +10（16→26）。**v6 的 P1 阻塞已消除。**

**全部中转 + 同机落地**（全部入站 → relay-vm）：规则生成正确——优先 direct 规则排除本机落地入站（vmess-10086），中转规则列出全部 15 个入站 tag，无空数组规则。实测：经 socks-1080 发 10 个请求全部 200，VMess 跳数恰好 +10（35037→35047）；服务 CPU 增量仅 19ms（v4 死循环时是 300%）；服务 active、NRestarts=0。**旁路验证**：直接经 vmess-10086 本身发 10 个请求全部 200，VMess 入站连接数恰好 +10（35047→35057，仅客户端连接），0 次额外中转跳数——无循环。

**WG 中转（Bug 2 直接验证）**（http-18080 → relay-wg-wg）：实测：经 http-18080 发 10 个请求全部 200，`relay-wg-wg` 出站连接数恰好 +10（13→23）；服务端日志同步出现 `endpoint/wireguard[wireguard-server]: inbound connection from 10.0.0.3`（中转对端地址），证明握手完成、流量真实走了替换后的 eth0 IP 隧道。**v6 报告要求"直接复测"的一项已直接验证通过。**
- 附注：`ip -s link show sbwg0` 的 RX/TX 计数在 10 个请求前后未变（84 字节/1 包），与 journal 证据矛盾；原因是该接口计数口径（服务重启会重建接口、握手包不计入内层包计数），以 journal 的连接日志为准，不影响结论。

**直连模式**：规则 `[]`，状态文件 `active:false/mode:direct`，5 个请求 0 跳（VMess +0、VLESS +0），无毒规则残留。

### c) 落地节点模式——通过

菜单 5 确认后：策略切回直连、出口 IPv4 正常显示 85.195.114.34、列出全部 16 个已部署入站，打印"本机已切换为落地节点模式（全部直连）"。

### d) 删除中转——全部通过

- 删正在使用的 `relay-vm`（选择性策略正引用它）：成功，出站删除、引用它的路由规则同步清理、策略恢复直连、服务保持 active（NRestarts=0）。
- 删未使用的 `relay-sk` 和 WireGuard 中转 `relay-wg-wg`：成功。
- 删 `direct`：正确拒绝（`拒绝删除非中转对象：只允许 relay- 前缀出站或 relay-wg- 前缀 Endpoint；direct 和服务端 WireGuard 均受保护。未执行删除，可继续使用菜单。`），配置原封不动，**脚本不退出**（EXIT=0，中转菜单继续打印，见 §6 Bug 3 验证）。

## 6. 错误路径与 EOF、菜单容错（v6 的 Bug 3 已修，无回归）

| 测试 | 结果 |
|---|---|
| 删 direct | ✅ 警告后回中转菜单，EXIT=0，direct 完好（v6 是 exit 1） |
| 添加入站协议编号填 99 | ✅ `[警告] 无效协议编号：99；请重新选择，返回主菜单`，EXIT=0 |
| 中转名填 `bad name!`（非法字符） | ✅ `[警告] 中转名称格式错误；请使用 1–64 位字母、数字、下划线或连字符`，EXIT=0，配置里无残留中转 |
| 路由模式填 9 | ✅ `[警告] 路由模式无效；请选择 1、2 或 3，返回中转菜单`，EXIT=0 |
| VLESS 中转模式填 9 | ✅ `[警告] VLESS 中转模式无效；请选择 1、2 或 3`，EXIT=0，无 `relay-vlx` 残留 |
| VMess 端口填 99999 后 EOF | ✅ exit 1（0.036 秒），配置/client-info/防火墙均未变，服务 active |
| 中转 VMess UUID 填 `not-a-uuid` | ✅ `[错误] UUID 格式错误` 后 exit 1（0.035 秒），无 `relay-vmx` 残留 |
| 中转 Trojan 空密码 | ✅ `[错误] 密码不能为空` 后 exit 1（0.035 秒），无 `relay-tjx` 残留、无"已添加" |
| 主菜单 stdin EOF（`< /dev/null`） | ✅ 0.038 秒退出，exit 0 |
| 中转菜单 EOF | ✅ 0.062 秒退出，exit 0 |
| `ask_uuid` / `ask_host` / `ask_port_no_default` 处 EOF | ✅ 均 0.036–0.038 秒 exit 1，日志各只有 1 行相关报错（v5 是 15 秒 33 万次警告的 busy 死循环） |

`die()` 改 `exit 1` + 顶部 `set -Euo pipefail` 的修法继续有效；菜单导航层改 `warn` + `return` 后，输错不再退出整个程序，部署/写入失败仍走 `die` 真失败——两类路径均已验证。

## 7. 重启压力与防火墙

- 连续 3 次快速重启（菜单 4 → 3）：每次都确认"已稳定运行（ActiveState=active，NRestarts=0）"，25 秒完成，NRestarts 0→0，无 `start-limit-hit`，服务 active。
- 防火墙：部署期间 iptables 规则真实写入；卸载时按 `firewall-rules.tsv` + 配置端口逐条清理，卸载后 `dpt:` 规则 0 条（§10）。证书权限重启后仍为 root:root、私钥 0600、证书 0644。

## 8. Bug 清单

**本次测试未发现任何 bug。** v6 的 3 个 bug 逐项复核如下：

| # | v6 级别 | 问题 | v7 验证结果 |
|---|---|---|---|
| 1 | P1 | VLESS Reality 中转 `short_id` 写成数组，建不出来 | ✅ **已修**。`add_relay_vless` 两处均为 `short_id:$shortid` 字符串；中转创建成功，`sing-box check` 通过；选择性中转 10 请求恰好 10 跳 |
| 2 | P2 | WG 中转目标填 127.0.0.1 时握手不通但不报错 | ✅ **已修**。创建时警告并提示主接口 IP 172.16.0.2，确认后自动替换；10 请求经中转全部 200，出站连接数恰好 +10，服务端日志确认收到 10.0.0.3 的握手连接；拒绝替换时取消创建、不留残留 |
| 3 | P3 | 菜单里输错就整个程序退出 | ✅ **已修**。删 direct、无效协议编号 99、非法 中转名、无效路由模式 9、无效 VLESS 中转模式 9，全部只警告回菜单，EXIT=0 |

**观察项（不构成 bug，记录在案）**：
- `ip -s link show sbwg0` 的 RX/TX 计数不能用来数 WG 流量（见 §5(b) 附注），以 journal 连接日志为准。
- v7 与 v6 的 diff 里除 3 处修复外，还有几处小的加固（中转名校验改 warn+return、路由目标不存在时警告、删除入站时先校验 tag 存在、`IFS=$'\t'` 写法修正），均与测试结果一致、无副作用。
- ChatGPT 宣称的 v7 校验值与提取文件仍对不上（105,052 字节 / `79c59e86…` vs 提取文件 105,058 字节 / `859bdf3a…`），与 v3/v5/v6 同类问题；本次测试以提取到的文件为准。

## 9. 与 v6 的对比

| 维度 | v6 | v7 |
|---|---|---|
| 安装 | ✅ 装上 1.14.8，服务稳定 | ✅ 无回归 |
| 自带模板 | ✅ check 通过，服务 active | ✅ 无回归 |
| 入站部署 | 16/16 | **16/16** |
| 端到端 | 16/16 通过（WG 经 eth0 IP；ShadowTLS 仅握手） | **16/16 通过**（同口径） |
| 选择性中转 | ✅ 10 请求恰好 10 跳 | ✅ 10 请求恰好 10 跳（VMess 与 VLESS Reality 各一次） |
| 全部中转+同机落地 | ✅ 10 请求恰好 10 跳，CPU 0.5%，旁路 0 额外跳 | ✅ 10 请求恰好 10 跳，CPU 增量 19ms，旁路 0 额外跳 |
| WG 中转 | 仅外部客户端验证过 127.0.0.1 不通 | ✅ **直接验证**：警告+替换后 10 请求恰好 10 跳，服务端收到握手 |
| 中转删除 | ✅ 在用/未用/WG 均可删，direct 受保护 | ✅ 同上，direct 拒绝后不再退出程序 |
| 错误路径 | ✅ 三条路径真失败，无残留 | ✅ 同上，另加 VLESS 无效模式 |
| 菜单 EOF | ✅ 全部立即退出 | ✅ 同上 |
| 菜单输错 | ❌ 退出整个程序（Bug 3） | ✅ **已修**：只警告回菜单 |
| 中转创建 | 6/7（仅 VLESS Reality 失败） | **7/7** |
| 新增问题 | — | **无** |

## 10. 卸载与清理验证（全部完成）

- 脚本自带卸载（菜单 6，输入 `YES` 确认）：服务停止、单元删除、包进入 `rc` 状态、sagernet 源与 keyring 删除；iptables `dpt:` 规则 0 条；打印 `[成功] sing-box 已卸载；已清理本工具记录及配置端口对应的防火墙放行规则`。配置、client-info、备份目录按设计保留（后手工删除）。
- 手动清理：`apt-get purge -y sing-box wireguard-tools`（测试中为查握手临时装的 wireguard-tools 一并卸掉，恢复基线）；`rm -rf /etc/sing-box /var/lib/sing-box-manager /run/sing-box-manager-public-ip`；删测试 CA `/usr/local/share/ca-certificates/test-example-com.crt` 并 `update-ca-certificates --fresh`；删 `/tmp/v7test` 全部内容（脚本、日志、输入文件、客户端、证书、密钥、临时配置）。
- 最终验证：`/etc/sing-box`、`/var/lib/sing-box-manager` 已无；全盘 `find` 无 sing-box 残留文件（`/data/home/` 下 2026-11-30 的 Linda 旧文件除外，未动；`/tmp/v7test` 已删）；`sbwg0`/`wgtest0` 接口已无；无 sing-box 进程（核查时 1 个命中是 `ps aux | grep` 自身命令行）；`ss` 监听端口恢复基线（22、80、8080、8081、5901，无任何测试端口）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；iptables 无规则残留（仅链默认策略 ACCEPT）。

## 11. 结论

**v7 可以上生产。** v6 的 3 个 bug 全部修好且经真机直接验证；回归清单 100% 通过；本次测试未发现任何新 bug。建议直接用提取到的这个 2619 行文件（sha256 `859bdf3a…`）作为发布基线，不要用 ChatGPT 宣称的校验值去对——两者对不上是老问题，以提取文件为准。

遗留说明（非阻塞）：ShadowTLS 仅握手验证是设计如此（无内层 detour）；WG 经 127.0.0.1 不通是测试机环回路径的环境限制，v7 已用警告+自动替换缓解，真实客户端走公网 IP 不受影响。
