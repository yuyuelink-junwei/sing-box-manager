# sing-box 多协议安装脚本 v6 真机测试报告

- **脚本**：`~/workspace/sing-box/sing-box-manager-v6.sh`（v6.0.0，101,728 字节，sha256 `c802e3a73e120d2dd3ce7f40185b8e55e75b5d7871f2dce0a96e4b7d1cdf7dca`，2554 行）
- **测试机**：InstaBox free-machine（Debian 13 trixie，x86_64，公网 IP 85.195.114.34，SSH 经 `~/bin/ssh-instabox`）
- **测试时间**：2026-12-06 22:43–23:04（UTC，机器时间 Dec 06 22:43–23:04）
- **结论先行：v6 不能上生产，但已是三个版本里最接近可用的一个。** 16/16 入站部署 + 16/16 端到端通过；安装、模板、重启、防火墙、证书权限、密码、路由生成、中转删除、错误路径、EOF 全部通过；v5 的 20 个 bug 里 19 个确认已修。**只剩 1 个 P1 阻塞**：VLESS Reality 中转出站建不出来（`short_id` 写成数组，出站要求字符串；v5 写的是字符串，属回归）。另有 1 个 P2（WG 中转目标填 127.0.0.1 时握手不通但不报错）和 1 个 P3（菜单里输错就整程序退出）。其余全部通过。
- **基线说明**：ChatGPT 承认 v6 是按对话工作区里那份 2453 行文件改的，不是真机测试过的 2028 行 v5 文件；提取到的 v6 文件 SHA `c802e3a7…` 与 ChatGPT 宣称的 `94f8cd3c…` 也对不上。测试的就是提取到的这个 2554 行文件，原样测试，未补行数、未改脚本。**基线差异核查结论**：逐项对照 v5 报告已修清单，v6 里只有 VLESS 中转 `short_id` 一处是"v5 已修好、v6 又坏了"（v5 中转写 `short_id:$sid` 字符串，v6 写 `short_id:[$shortid]` 数组），其余 19 项均未回归。

## 1. 测试环境与方法

- 测试前快照：监听端口 22（sshd）、80/8081（团队主页 nginx）、8080（NetCommand Pro nginx）、5901（Xvnc）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200，团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；未装 sing-box。测试全程没动 NetCommand Pro 容器、团队主页 nginx 和上述端口。
- 菜单操作用 stdin 喂选项（管道方式）；TLS 协议用 openssl 自签证书（域名 test.example.com，SAN，365 天），只用于本次测试；测试 CA 装进系统证书库（供 Naive 客户端和中转 TLS 校验用）。
- 端到端客户端测试在测试机本机跑（本 VM 出口会拦截到 85.195.114.34 的出站 TCP，无法直连测试机），客户端为 sing-box 1.14.8 二进制 + libcronet.so。测试用的 UUID/密码/密钥全是临时生成，清理时已删。
- 跳数统计方法：以 `journalctl -u sing-box` 里目标入站的 `inbound connection` 行数为准，用测试前后差值计数（绝对值含 v4/v5 旧日志，不可用；`--since` 按秒取整会把同秒的旧条目算进来，改用差值法后复核无误）。
- **注意**：`/data/home/` 下有 2026-11-30 的 sing-box 文件（`bin/sing-box`、`sing-box-config.json`、`sing-box.log`），是 Linda 自己的旧文件，与本次测试无关，未动。v5 报告"全盘 find 无残留"的说法不准确（当时就已存在这些文件）。

## 2. 启动与安装

| 步骤 | 结果 |
|---|---|
| 原版脚本启动 | ✅ 正常。`set -Euo pipefail` + `die(){ exit 1; }`，无启动崩溃。 |
| 安装 sing-box（菜单 1） | ✅ **通过（v5 P0 已修）**。Sagernet APT 源配上（`/etc/apt/sources.list.d/sagernet.sources` + keyring），`apt-get install -y sing-box` 装上 1.14.8；`BIN=/usr/bin/sing-box` 与 deb 位置一致；`init_config` 强制写自家模板（覆盖 deb 默认配置，不再占 8080）；`restart_service` 检查返回值 + 安装后复核 `ActiveState=active`，打印"sing-box 安装完成，服务已稳定启动"时服务确实在跑（MainPID 220416，NRestarts=0）。 |
| 自带模板 | ✅ **通过（v5 P0 已修）**。模板 DNS 只有 `{"tag":"manager-local-dns","type":"local"}`，无 `dns` 出站；`sing-box check` 通过，服务 active。 |
| restart_service | ✅ 每次部署后都打印"已稳定运行（ActiveState=active，MainPID=…，NRestarts=0）"，NRestarts 全程 0。快速连续重启 3 次（§7）无 start-limit-hit。 |

## 3. 入站部署（16 个：16 成功）

部署后逐个验证：`sing-box check` 通过、服务 running、端口在监听。

| 协议 | 端口 | 部署 | 备注 |
|---|---|---|---|
| VLESS + Reality | 443 | ✅ | 服务端私钥不再写进 client-info.txt（显示"保存在服务器配置文件"），v5 Bug 18 已修 |
| VLESS + WS + TLS | 8443 | ✅ | |
| VMess TCP | 10086 | ✅ | `users[0]` 只有 uuid + alterId，无 `security` 字段（v5 Bug 4 已修） |
| VMess + WS + TLS | 8447 | ✅ | 同上 |
| Trojan | 8444 | ✅ | |
| Shadowsocks（默认方法） | 8388 | ✅ | 默认方法 2022-blake3-aes-128-gcm，密码 `g5MKD/+86zsHrKXk2DQpEg==`（16 字节 base64，长度正确；v5 Bug 15 已修） |
| Hysteria2 | 8445 UDP | ✅ | |
| SOCKS5 | 1080 | ✅ | |
| HTTP | 18080 | ✅ | 未用默认 8080（已被 NetCommand Pro 占用） |
| Mixed | 2080 | ✅ | |
| AnyTLS | 9443 | ✅ | |
| TUIC | 8446 UDP | ✅ | `tls.alpn: ["h3"]` 已有（v5 Bug 13 已修） |
| WireGuard Endpoint | 51820 UDP | ✅ | `generate wg-keypair` 正常出密钥；peer `address` 字符串 + `port` 数字（v5 Bug 10/11 已修）；服务端私钥不在 client-info.txt |
| Naive | 9444 | ✅ | |
| ShadowTLS | 8448 | ✅（部署+握手） | v3 入站，无非法 `tls` 字段（v5 Bug 16 已修）；`openssl s_client` 拿到真实 Apple 证书（TLSv1.3），普通 TLS 客户端被拒（`hmac mismatch`），与 v4 结论一致 |
| Snell | 6160 | ✅ | 显示"Snell v5"真实版本（v4 Bug 12 已修） |

**TLS 证书（v5 Bug 14/19 已修）**：`ask_tls` 不用 `cp -a`，改用 `install -o root -g root -m 0644/0600`，文件名带时间戳+随机后缀；7 个 TLS 协议共产生 7 对证书，全部 root:root、私钥 0600、无覆盖、无孤儿文件。

**防火墙**：✅ 17 条 iptables ACCEPT 规则真实写入（15 个入站端口，SS 占 tcp+udp 两条）；无 ufw/firewalld 时走 iptables 分支。卸载后 0 条残留（§10）。

**链接地址（v5 Bug 17 已修）**：`PUBLIC_IP_CACHE` 已定义，所有链接和 client-info 里的服务器地址都是真实的 85.195.114.34，无空白。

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
| Naive 9444 | ✅（客户端需装测试 CA + 二进制旁放 libcronet.so） |
| Snell 6160 | ✅（服务端 v5，客户端填 version 4；与 v4/v5 结论一致） |
| ShadowTLS 8448 | ⚠️ 仅握手验证（见 §3；无内层 detour，设计如此） |
| WireGuard 51820 | ✅（经 eth0 IP 172.16.0.2 握手成功，200 / 85.195.114.34；见下） |

**WireGuard 说明**：WG 客户端须用 1.14 的 endpoint 形式（`endpoints[]`，1.14 已移除 wireguard 出站）。经 **127.0.0.1:51820 握手永远不完成**（客户端反复发 initiation、服务端无响应，`tcpdump -i lo` 0 个包）：服务端 WG 的 UDP 套接字按接口绑定（`0.0.0.0%eth0` 等，无 lo 套接字），环回包到不了。改走 eth0 IP 172.16.0.2:51820 后立即握手成功、200。**这是测试环境环回路径的限制，不是脚本配置错**（配置 `check` 通过、51820 全接口监听、密钥对验证匹配、sbwg0 接口 UP）；真实客户端走公网 IP 不受影响。见 Bug 2。

## 5. 中转 / 落地场景

### a) 中转出站创建（7 个：6 成功，1 失败）

| 中转 | 目标 | 结果 |
|---|---|---|
| VLESS `relay-vl` → Reality 443 | 127.0.0.1:443 | ❌ `short_id` 写成数组（Bug 1，P1）；失败后脚本 exit 1，未写 client-info、未谎报成功 |
| VLESS `relay-vl2` → WS+TLS 8443 | 127.0.0.1:8443 | ✅（补测，见下） |
| VMess `relay-vm` → VMess 10086 | 127.0.0.1:10086 | ✅ |
| Trojan `relay-tj` → Trojan 8444 | 127.0.0.1:8444 | ✅，密码干净 |
| Shadowsocks `relay-ss` → SS 8388 | 127.0.0.1:8388 | ✅，密码干净 |
| Hysteria2 `relay-hy` → Hysteria2 8445 | 127.0.0.1:8445 | ✅，密码干净 |
| SOCKS5 `relay-sk` → SOCKS 1080 | 127.0.0.1:1080 | ✅，密码干净 |
| WireGuard `relay-wg-wg` → 172.16.0.2:51820 | 172.16.0.2:51820 | ✅，peer `address` 字符串 + `port`（v5 Bug 11 已修）；用已知客户端私钥配对服务端 peer |

**带密码的中转认证**：✅ 配置文件里 4 个带密码中转存入的密码全部干净，无前导 `\n`（v4 P0、v5 已修，本次仍通过）。`warn_if_local_target` 在添加本机目标中转时正确打印警告。

### b) 路由策略：选择性 / 全部 / 直连——全部实测通过（v5 P0 已修）

**选择性中转**（http-18080 → relay-vm）：规则生成正确——
```json
[{"inbound":["vmess-tcp-10086"],"action":"route","outbound":"direct"},
 {"inbound":["http-18080"],"action":"route","outbound":"relay-vm"}]
```
实测：经 http-18080 发 10 个请求全部 200，VMess 入站连接数恰好 +10；经 socks-1080 发 10 个请求全部 200，VMess 连接数 +0（直连）。无 `{inbound: []}` 毒规则，不累积旧规则。

**全部中转 + 同机落地**（全部入站 → relay-vm）：规则生成正确——优先 direct 规则排除本机落地入站（vmess-10086），中转规则列出全部 15 个入站 tag，无空数组规则。实测：经 socks-1080 发 10 个请求全部 200，VMess 跳数恰好 +10；CPU 0.5%（v4 死循环时是 300%）；服务 active、NRestarts=0。**旁路验证**：直接经 vmess-10086 本身发 10 个请求全部 200，VMess 入站连接数恰好 +10（仅客户端连接），0 次额外中转跳数，CPU 0.3%——无循环。v4 的死循环和 v5 的静默直连都已修好。

**VLESS WS 中转补测**（relay-vl2）：选择性 http-18080 → relay-vl2，10 个请求全部 200，VLESS-WS 入站连接数恰好 +10。证明 VLESS 中转除 Reality 分支外正常，Bug 1 只影响 Reality 模式。

**直连模式**：规则 `[]`，状态文件 `active:false/mode:direct`，5 个请求 0 跳，无毒规则残留。

### c) 落地节点模式——通过

菜单 5 确认后：策略切回直连、出口 IPv4 正常显示 85.195.114.34（v5 是空白）、列出全部已部署入站，`[成功] 落地节点模式已启用`。

### d) 删除中转——全部通过（v5 P1 已修）

- 删正在使用的 `relay-vm`（选择性策略正引用它）：成功，出站删除、引用它的路由规则同步清理、策略恢复直连、服务保持 active（NRestarts=0）。
- 删未使用的 `relay-sk` 和 WireGuard 中转 `relay-wg-wg`：成功。
- 删 `direct`：正确拒绝（`拒绝删除非中转对象：只允许 relay- 前缀出站或 relay-wg- 前缀 Endpoint`），配置原封不动。但注意：拒绝时 `die` 让整个脚本 exit 1 退出菜单（见 Bug 3）。

## 6. 错误路径与 EOF（v5 系统性问题已修）

| 测试 | 结果 |
|---|---|
| VMess 端口填 99999 后 EOF | ✅ exit 1，配置/client-info/防火墙均未变，服务 active |
| 中转 VMess UUID 填 `not-a-uuid` | ✅ `[错误] UUID 格式错误` 后 exit 1，无 `relay-vmx` 残留 |
| 中转 Trojan 空密码 | ✅ `[错误] 密码不能为空` 后 exit 1，无 `relay-tjx` 残留、无"已添加" |
| 主菜单 stdin EOF（`< /dev/null`） | ✅ 0.035 秒退出，exit 0 |
| 中转菜单 EOF | ✅ 立即退出，exit 0 |
| `ask_uuid` / `ask_port_no_default` / `ask_host` 处 EOF | ✅ 均 0.04–0.06 秒 exit 1，日志各只有 1 行相关报错（v5 是 15 秒 33 万次警告的 busy 死循环） |

`die()` 改 `exit 1` + 顶部 `set -Euo pipefail` 的修法有效：三条错误路径全部真失败，无假成功、无 client-info 残留、无防火墙误开。

## 7. 重启压力与防火墙

- 连续 3 次快速重启（菜单 4 → 3）：每次都确认"已稳定运行（ActiveState=active，NRestarts=0）"，25 秒完成，NRestarts 0→0，无 `start-limit-hit`，服务 active。
- 防火墙：部署期间 17 条 iptables 规则真实写入；卸载时按 `firewall-rules.tsv` + 配置端口逐条清理，卸载后 0 条（§10）。

## 8. Bug 清单

| # | 级别 | 问题 | 根因 / 位置 | 证据 |
|---|---|---|---|---|
| 1 | P1 | VLESS Reality 中转出站永远建不出来 | `add_relay_vless`（约 1595、1601 行）把 `short_id` 写成数组 `[$shortid]`；出站 Reality 的 `short_id` 是字符串类型（入站才是数组，脚本把入站写法抄进了出站） | `sing-box check`：`outbounds[1].tls.reality.short_id: json: cannot unmarshal array into Go struct field ... of type string`；**回归**：v5 中转写的是 `short_id:$sid` 字符串。修法：两处都改成 `short_id:$shortid` |
| 2 | P2 | WG 中转目标填 127.0.0.1 时握手永远不通，但脚本不报错 | 服务端 WG 的 UDP 套接字按接口绑定、无 lo 套接字；中转 WG Endpoint（`system:false`）与外部客户端走同一路径，环回包到不了服务端（`tcpdump -i lo` 0 个包）；配置合法、服务正常、无任何报错，用户会以为中转可用实则不通 | 外部客户端经 127.0.0.1 握手 5 秒重试永不完成，经 eth0 IP 立即成功；本报告只直接验证了外部客户端，**中转 WG 经 127.0.0.1 的表现是同机制推断，v7 回归时须直接复测**。修法建议：建 WG 中转时若目标是 127.0.0.1/localhost，警告并建议改填本机 eth0/公网 IP，或自动解析成主接口 IP |
| 3 | P3 | 菜单里输错就整个程序退出 | `die()` 改成 `exit 1` 后，菜单导航路径上的输入校验（删 direct、无效协议编号、无效中转名等）也直接退出进程，用户要重跑脚本才能继续 | 删 direct 被拒后 exit 1。修法：菜单层的输入错误用 `warn` + `return` 回菜单，只保留部署/写入失败走 `die` |

**已确认修好的（v5 的 20 个 bug，本次全部复核通过，除 Bug 1 的回归外）**：安装（sagernet 源、BIN 路径）、模板 dns 出站、VMess `security`、中转路由生成（全部/选择性/直连实测跳数正确）、`restart_service`（ActiveState + NRestarts 判定 + `reset-failed`）、中转删除 jq、系统性假成功（die + set -Euo pipefail）、VLESS 中转 utls（WS 模式实测通过；Reality 模式被 Bug 1 挡住未及验证）、WG 两处（`wg-keypair`、中转 `$peer_host`）、ask_* EOF 死循环、TUIC alpn h3、证书权限（root:root 0600 + 随机后缀）、SS 默认方法密钥长度、ShadowTLS 非法 `tls` 字段、`public_ip` 空地址、Reality 私钥进 client-info、证书同秒覆盖。

## 9. 与 v5 的对比

| 维度 | v5 | v6 |
|---|---|---|
| 安装 | 装不上（无 sagernet 源） | ✅ 装上 1.14.8，服务稳定 |
| 自带模板 | dns 出站非法，crash-loop | ✅ check 通过，服务 active |
| 入站部署 | 12/16 | **16/16** |
| 端到端 | 12/12 已部署的通过（TUIC 需手工补 alpn） | **16/16 通过**（WG 经 eth0 IP；ShadowTLS 仅握手） |
| 选择性中转 | 静默失效（10 请求 0 跳） | ✅ 10 请求恰好 10 跳 |
| 全部中转+同机落地 | 静默直连（10 请求 0 跳） | ✅ 10 请求恰好 10 跳，CPU 0.5%，旁路 0 额外跳 |
| 中转删除 | 什么都删不掉还谎报成功 | ✅ 在用/未用/WG 均可删，direct 受保护 |
| 错误路径 | 假成功遍地 | ✅ 三条路径真失败，无残留 |
| 菜单 EOF | ask_* 死循环 | ✅ 全部立即退出 |
| 中转创建 | 5/7（VLESS 缺 utls、WG jq 错） | 6/7（仅 VLESS Reality 短 id 数组错） |
| 新增问题 | — | Bug 1（VLESS Reality 中转回归）、Bug 3（菜单输错即退出） |

## 10. 卸载与清理验证（全部完成）

- 脚本自带卸载（菜单 6，输入 `YES` 确认）：服务停止、单元删除、包进入 `rc` 状态、sagernet 源与 keyring 删除；17 条 iptables 规则全部清理（0 条残留）；打印 `[成功] sing-box 已卸载；已清理本工具记录及配置端口对应的防火墙放行规则`。配置、client-info、备份目录按设计保留。
- 手动清理：`apt-get purge -y sing-box wireguard-tools tcpdump`（测试中为装客户端工具临时装的两个包一并卸掉，恢复基线）；`rm -rf /etc/sing-box /var/lib/sing-box-manager /etc/wireguard/wgtest0.conf`；删测试 CA `/usr/local/share/ca-certificates/test-example-com.crt` 并 `update-ca-certificates --fresh`；删 `/tmp/v6test` 全部内容（脚本、日志、输入文件、客户端、证书、.deb、临时配置）及 `/run/sing-box-manager-public-ip`、apt 缓存的 .deb。
- 最终验证：全盘 `find` 无 sing-box 残留文件（`/data/home/` 下 2026-11-30 的 Linda 旧文件除外，未动）；`sbwg0`/`wgtest0` 接口已无；无 sing-box 进程；`ss` 监听端口恢复基线（22、80、8080、8081、5901，无任何测试端口）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；iptables dport 规则 0 条。

## 11. 给 v7 的修复建议（按优先级）

1. **修 Bug 1**：`add_relay_vless` 的两处 `short_id:[$shortid]` 改成 `short_id:$shortid`（出站 Reality 要求字符串）；修完后重测 VLESS Reality 中转创建 + 选择性中转跳数（10 请求应恰好 10 跳）。
2. **修 Bug 2**：WG 中转目标为 127.0.0.1/localhost 时警告并建议改填本机主接口 IP（或自动解析）；v7 回归须直接测一次"WG 中转 → 127.0.0.1:51820"确认行为。
3. **修 Bug 3**：菜单导航层的输入错误（删 direct、无效编号/名称）改 `warn` + `return` 回菜单，不要 `die` 退出整个程序；部署/写入失败继续走 `die`。
4. **回归测试清单（v7 交回后必跑）**：安装→模板 `check` + 服务 active；16 入站逐个部署+端到端（含 WG 经 eth0 IP）；7 中转创建（含 VLESS Reality）；全部/选择性/直连三场景各跑 10 请求并数中转跳数（不能只看 200）；在用/未用/WG 中转删除；direct 删除拒绝；EOF 与空密码/非法 UUID；证书权限（服务重启后仍 active）；连续重启 3 次 NRestarts 不变。
