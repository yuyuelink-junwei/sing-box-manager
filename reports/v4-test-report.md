# sing-box 多协议安装脚本 v4 真机测试报告

- **脚本**：`~/workspace/sing-box/sing-box-manager-v4.sh`（v4.0.0，71,291 字节，sha256 `268032560c0484acc3af53c6269907a7620de1d037f85abf9fe07508ed73d5ad`）
- **测试机**：InstaBox free-machine（Debian 13 trixie，x86_64，公网 IP 85.195.114.34，SSH 经 `~/bin/ssh-instabox`）
- **测试时间**：2026-12-06 20:00–20:35（UTC+8，机器时间 Dec 06 20:xx）
- **结论先行：v4 不能上生产。** 它修好了 v3 的 P0（菜单打不开），但带进 7 个新/未修的严重问题，其中 3 个是 P0（原版脚本启动即崩、安装报成功但服务没起来、所有带密码的中转出站认证必败）。16 个入站里 14 个可部署、14 个端到端跑通；选择性中转和落地模式可用；全部中转（同机落地）会路由死循环；正在使用的中转删不掉（Claude 审 v3 时指出的问题，v4 没修）。
- **重要说明**：工作区里的 v4 文件没有被改过。测试用的是测试机上的一份打补丁副本 `/tmp/sing-box-manager-v4-patched.sh`，与原版只差一行（见 Bug 1），测试结束已随清理全部删除。

## 1. 测试环境与方法

- 测试前快照：监听端口 22（sshd）、80/8081（团队主页 nginx）、8080（NetCommand Pro nginx）、5901（Xvnc）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200，团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；未装 sing-box。测试全程没动 NetCommand Pro 容器、团队主页 nginx 和上述端口。
- 菜单操作用 stdin 喂选项（管道方式）；TLS 协议用 openssl 自签证书（域名 test.example.com，SAN，365 天），只用于本次测试。
- 端到端客户端测试在测试机本机跑（本 VM 出口会拦截到 85.195.114.34 的出站 TCP，无法直连测试机），客户端为 sing-box 1.14.8 二进制 + libcronet.so，测试 CA 装进系统证书库。测试用的 UUID/密码/密钥全是临时生成，清理时已删。

## 2. 启动与安装

| 步骤 | 结果 |
|---|---|
| 原版脚本启动 | **失败（P0，新 bug）**。`PRETTY_NAME: unbound variable`，脚本直接退出。根因：`require_system`（第 68 行）把 `ID PRETTY_NAME VERSION VERSION_ID NAME` 声明为函数局部变量再 `source /etc/os-release`，而 `main_menu`（约第 2198 行）在 `set -u` 下读全局 `PRETTY_NAME`。修复：把那行改成 `local VERSION` 即可（`bash -n` 通过）。此后全部测试用打补丁副本。 |
| 安装 sing-box | 装上 1.14.8（官方 APT 源）+ 依赖（jq、uuid-runtime、gnupg 等）。但**安装报成功时服务其实没起来**：官方 deb 自带一个默认 `/etc/sing-box/config.json`（Shadowsocks 入站占 8080 端口 + DNS 劫持规则），脚本 `init_config` 只在配置文件不存在时才写模板（第 710 行），于是保留了 deb 默认配置；8080 已被 NetCommand Pro 的 nginx 占用，服务启动失败（`bind: address already in use`）。`install_singbox`（约第 668 行）调了 `restart_service` 却不检查返回值，照样打印 `[成功] sing-box 安装完成`。 |
| v4 自带模板 | 模板里的 DNS 用了旧格式（`{"address": "local"}` 不带 `type`），sing-box 1.14 已移除旧格式，`sing-box check` 直接报错 `legacy DNS server formats are deprecated in 1.12.0 and removed in 1.14.0`。 workaround：手动写了一个空配置（DNS `{"tag": "manager-local-dns", "type": "local"}` + direct 出站 + `default_domain_resolver` + `auto_detect_interface`），`sing-box check` 通过，服务 active。 |

## 3. 入站部署（16 个：14 成功，2 失败）

部署后逐个验证：`sing-box check` 通过、服务 running、端口在监听。

| 协议 | 端口 | 部署 | 备注 |
|---|---|---|---|
| VLESS + Reality | 443 | ✅ | |
| VLESS + WS + TLS | 8443 | ✅ | 证书放 `/etc/sing-box/testcert` 后才成功（见下） |
| VMess TCP | 10086 | ✅ | |
| Trojan | 8444 | ✅ | |
| Shadowsocks | — | ❌ | 脚本写 `network:"tcp,udp"`（字符串，第 1025 行），`sing-box check` 报错 `unknown network: tcp,udp`；应写成列表 `["tcp","udp"]` 或省略。配置未改动，服务继续跑。 |
| Hysteria2 | 8445 UDP | ✅ | |
| SOCKS5 | 1080 | ✅ | |
| HTTP | 18080 | ✅ | 未用默认 8080（已被 NetCommand Pro 占用） |
| Mixed | 2080 | ✅ | |
| AnyTLS | 9443 | ✅ | |
| TUIC | 8446 UDP | ✅ | |
| VMess + WS + TLS | 8447 | ✅ | |
| WireGuard Endpoint | — | ❌ | `sing-box check` 报错 `endpoints[0].peers[0].address: json: cannot unmarshal array into Go struct field WireGuardPeer.peers.address of type string`。脚本把 peer 地址写成数组，且用了不存在的 `endpoint` 字段；官方文档确认 peer 字段是 `address`（字符串）+ `port`（数字）。另：服务器 WG 私钥仍写进 client-info.txt（v4 声称已不展示，实际仍在）。 |
| Naive | 9444 | ✅ | |
| ShadowTLS | 8448 | ✅（仅部署+监听） | 入站没有内层 detour，没有可用的代理路径（Claude 的结论成立）；见第 5 节握手验证。 |
| Snell | 6160 | ✅ | 配置正确（version 5、psk、obfs none），但显示字符串写 "Snell v1"，纯显示 bug。 |

**TLS 证书问题（影响全部 7 个 TLS 协议）**：第一次部署时 7 个 TLS 协议全失败，重启报错 `read certificate: open /tmp/testcert/cert.pem: no such file or directory`。根因是脚本的 systemd 单元设了 `PrivateTmp=true`（+ `ProtectSystem=strict`），服务看不到 /tmp；而 `sing-box check` 在非沙箱下跑能通过，掩盖了失败。每次回滚都正常恢复。把证书移到 `/etc/sing-box/testcert` 后 7 个 TLS 协议全部署成功。

**防火墙**：v4 的 `firewall_open` 只处理 ufw/firewalld（iptables fallback 已删），本机两个都没有，只警告、不做任何事。

## 4. 端到端连通测试（14/14 通过）

客户端在测试机上，逐个协议走代理取 `http://example.com`，全部 `http=200`，出口 IP 均为 85.195.114.34：SOCKS5、HTTP、Mixed（socks 与 http 两种模式）、VLESS Reality、VLESS WS+TLS、VMess TCP、VMess WS+TLS、Trojan、Hysteria2、AnyTLS、TUIC、Snell、Naive（另加 Reality 走选择性中转、socks-1081 走中转，见第 5 节）。

测试驱动侧的修正（测试工具的问题，不是脚本 bug）：AnyTLS 出站没有 `username` 字段（只有 password）；Snell 客户端 version 只能填 4 或 6，不能填 5（文档：v5 线上协议与 v4 实际相同，无独立 v5 客户端）；Naive 出站不接受 `tls.insecure`，且客户端二进制旁必须放 libcronet.so（tar 包里自带，12 MB）。

## 5. 中转 / 落地场景

### a) 全部中转 — 两处严重问题

**问题 1：带密码的中转出站认证必败（P0，新 bug）。** 先建 SOCKS5 中转 `testrelay`（指向本机 127.0.0.1:1080，用户 testuser，密码手动输入），切全部中转后，日志显示路由确实走了中转（`outbound/socks[testrelay]` 去拨 SOCKS 入站），但认证失败：`socks5: authentication failed, username=testuser, password=`（空）。查配置发现存进去的密码是 `"\n71b8e787..."`——值前面多了一个换行符。

根因在 `ask_password_required`（第 553 行）：
```bash
read -r -s -p "密码（必填，不能包含反斜杠）：" value
echo          # ← 这一行是给 TTY 回显换行用的
...
echo "$value"
```
函数在 `$(...)` 里被调用时，那个空 `echo` 输出的换行成了捕获值的首字符，命令替换只去掉尾部换行，密码永远带一个前导 `\n`。**所有走 `ask_password_required` 的中转出站都受影响**（SOCKS、Trojan、Shadowsocks、Hysteria2、WireGuard 中转，第 1530/1546/1567/1584 行）。VMess 中转不受影响（它用 `ask_uuid_required`，没有多余 echo，UUID 存进去是干净的）。

**问题 2：全部中改 + 同机落地 = 路由死循环（P0，设计缺陷）。** 改用 VMess 中转 `vmessrelay`（指向本机 VMess TCP 10086，UUID 干净）重测：规则生效，但流量不通（curl 超时 000）。日志显示 25 秒内产生 **20,814 次** vmess 入站连接，sing-box CPU 冲到 300%。原因是全部中转规则是 `{"inbound": [], "action": "route", "outbound": "vmessrelay"}`，`inbound: []` 匹配所有入站——包括落地入站自己：中转出站拨入本机 VMess 入站后，该入站的出站流量又被同一条规则送回中转，如此循环。客户端断开后循环停止，服务没挂（策略切换时重启服务，新 PID，CPU 归零）。远程落地节点不会触发（拨号不经过本机入站），但脚本对“同机落地”既不排除也不警告，而这正是用户最可能先试的用法。

### b) 选择性中转 — 通过

- 只选 `vless-reality-443` 走 `vmessrelay`：Reality 客户端 `http=200`，出口 85.195.114.34；30 秒内 vmess 入站连接恰好 2 次（每个请求 1 次，无循环）；未选中的 SOCKS 直连 `http=200`。
- 选择性中转生效期间新增入站（SOCKS 1081）：脚本确实询问是否跟随中转，答 `y` 后 `relay-state.json` 的 `selected_inbounds` 和路由规则同时加上 `socks-1081`；socks-1081 走中转 `http=200`，出口 85.195.114.34。（注：第一次测 1081 时返回 000，是我取密码的 awk 命令写错了字段，重取后 200，不是脚本问题。）
- 中间插曲：手动删掉坏掉的 testrelay（jq 同时删出站 + 引用它的路由规则 + 状态文件改回 direct），直连流量恢复 200。

### c) 删除正在使用的中转 — 失败（Claude 审 v3 时指出的问题，v4 没修）

- 删**未使用**的中转（sparevmess）：成功。
- 删**正在使用**的中转：两次都失败。testrelay（全部中转策略下）和 vmessrelay（选择性中转策略下）删除时都报 `[错误] sing-box 校验失败，原配置未修改`，出站仍在、路由规则仍在、服务保持 active（没造成损坏，但删不掉）。
- 根因：`relay_delete` 的 jq 只删 `.outbounds` 和 `.endpoints`，不删 `.route.rules` 里引用该出站的规则；临时配置仍引用已删的出站，`sing-box check` 报 `outbound not found`，删除中止。Claude 在 v3 评审里给的修法（同一次 jq 里连路由规则一起删）v4 没采纳。

### 补充验证

- **手动 WireGuard Endpoint（区分脚本 bug 与平台能力）**：手写正确配置（`address` 字符串 + `port`，端口 51820）→ `sing-box check` 通过、服务 active、UDP 51820 全接口监听、日志干净。平台支持 WG Endpoint，失败纯属脚本配置写法错。验证后已移除，51820 关闭。
- **ShadowTLS 握手**：`openssl s_client` 连 8448 拿到真实 Apple 证书（www.apple.com，TLSv1.2，ECDHE-RSA-AES256-GCM-SHA384）；日志 `client hello verify failed: unexpected session id length`——普通 TLS 客户端被正确拒绝。完整端到端代理测不了（无内层 detour）。
- **落地节点模式**：确认 `y` 后正常工作——策略切回直连、出口 IPv4 显示 85.195.114.34（IPv6 检测失败，优雅处理）、列出全部 15 个已部署入站。但随后脚本陷入死循环（见 Bug 7），进程需用 timeout 杀掉；落地模式的功能结果已验证。

## 6. Bug 清单

| # | 严重度 | 问题 | 根因 / 位置 | 证据 |
|---|---|---|---|---|
| 1 | P0 | 原版脚本启动即崩 | `require_system` 第 68 行把 `PRETTY_NAME` 等声明为局部变量，`main_menu` 在 `set -u` 下读全局 | `PRETTY_NAME: unbound variable`，退出；改 `local VERSION` 后正常 |
| 2 | P0 | 安装报成功但服务没起来 | `init_config`（第 710 行）保留 deb 默认配置（SS 占 8080，与 NetCommand Pro 冲突）；`install_singbox` 不检查 `restart_service` 返回值 | 服务启动失败 `bind: address already in use`，仍打印 `[成功] sing-box 安装完成` |
| 3 | P0 | v4 自带配置模板 DNS 格式已被 1.14 移除 | 模板用旧格式 `{"address": "local"}` | `sing-box check`：`legacy DNS server formats are deprecated in 1.12.0 and removed in 1.14.0` |
| 4 | P0 | 所有带密码的中转出站认证必败 | `ask_password_required` 第 553 行 `read -s` 后多余 `echo`，`$(...)` 捕获到前导 `\n` | 存入密码 `"\n71b8..."`；日志 `socks5: authentication failed, username=testuser, password=` 为空 |
| 5 | P0 | 全部中转 + 同机落地路由死循环 | 规则 `inbound: []` 匹配落地入站自身 | 25 秒 20,814 次入站连接，CPU 300%，curl 超时 |
| 6 | P1 | 正在使用的中转删不掉 | `relay_delete` 的 jq 不删引用该出站的路由规则，临时配置校验失败 | 两次删除均报 `sing-box 校验失败，原配置未修改`（Claude v3 评审已指出，v4 未修） |
| 7 | P1 | 菜单在 stdin 到 EOF 后死循环 | `main_menu`/`relay_menu` 的 `read` 失败时不退出，空选项 → `warn 无效选项` → `sleep 1` → 循环；`run_action`（第 2110 行）用子 shell `( "$fn" )`，文件重定向 stdin 时子 shell 的缓冲读会丢掉剩余输入行 | 落地模式跑完后日志 90 秒涨 53KB、5 分钟涨 168KB（87 次菜单横幅、86 次“无效选项”），需 timeout/SIGTERM 杀掉 |
| 8 | P1 | Shadowsocks 部署失败 | 第 1025 行 `network:"tcp,udp"` 写成字符串 | `sing-box check`：`unknown network: tcp,udp` |
| 9 | P1 | WireGuard Endpoint 部署失败 | peer `address` 写成数组，且用了不存在的 `endpoint` 字段；服务器私钥仍进 client-info.txt | `sing-box check`：`cannot unmarshal array into Go struct field WireGuardPeer.peers.address of type string` |
| 10 | P2 | TLS 证书放 /tmp 时服务读不到 | systemd 单元 `PrivateTmp=true` + `ProtectSystem=strict`；`sing-box check` 在非沙箱下跑，掩盖失败 | 7 个 TLS 协议首次部署全失败 `open /tmp/testcert/cert.pem: no such file or directory`；证书移到 `/etc/sing-box/` 后全过 |
| 11 | P2 | 防火墙放行在无 ufw/firewalld 的机器上啥也不干 | `firewall_open` 只有 ufw/firewalld 分支，iptables fallback 已删 | 只警告，不执行 |
| 12 | P3 | Snell 显示写 "Snell v1" | 显示字符串写死 | 配置是 version 5，显示 v1 |

## 7. 卸载与清理验证（全部完成）

- 脚本自带卸载（菜单 6，输入 `YES` 确认）：apt 正常移除（`Removing sing-box (1.14.8)`），服务单元删除，apt 源 `sagernet.sources` 与 keyring 删除，服务 inactive。卸载按设计**保留** `/etc/sing-box`（配置、client-info.txt、备份、测试证书）和 `/var/lib/sing-box-manager`。
- 手动清理（卸载后）：`apt-get purge` 清掉 dpkg 的 rc 残留（`dpkg-query: no packages found matching sing-box`）；`rm -rf /etc/sing-box /var/lib/sing-box-manager`；删测试 CA 证书 `/usr/local/share/ca-certificates/test-example-com.crt` 并 `update-ca-certificates --fresh`；删 /tmp 下全部测试文件（脚本两份、测试证书、客户端目录、WG 密钥、临时配置、全部日志、apt 缓存的 .deb），本机 /tmp 的客户端文件也已删。
- 最终验证：全盘 `find` 无 sing-box 残留文件；`ss` 监听端口恢复基线（22、80、8080、8081、5901，无任何测试端口）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200。机器上没有残留的测试代理在监听。

## 8. 给 v5 的修复建议（按优先级）

1. `require_system` 只保留 `local VERSION`（或改用全局变量）；菜单循环里 `read` 失败（EOF）时直接退出；`run_action` 不要用子 shell 跑菜单函数。
2. `init_config` 安装时强制写脚本自己的模板（覆盖 deb 默认配置），且模板 DNS 用 1.14 格式；`install_singbox` 检查 `restart_service` 返回值，失败就报错而不是报成功。
3. `ask_password_required` 去掉 `read -s` 后的空 `echo`（或把密码输出写到 stderr 以外的通道）；顺带检查其它 `ask_*` 是否有同类问题。
4. Shadowsocks `network` 写成 `["tcp","udp"]`；WireGuard Endpoint 按官方字段重写（`address` 字符串 + `port`，去掉 `endpoint` 字段），且不要把服务器私钥写进 client-info.txt。
5. `relay_delete` 在同一次 jq 里同时删出站和引用它的路由规则，删完再同步状态文件。
6. 全部中转规则生成时，排除中转目标指向的本机入站（按目标端口反查入站 tag），或在目标是本机端口时明确警告会死循环。
7. TLS 证书默认放 `/etc/sing-box/` 下（不要放 /tmp）；`firewall_open` 补 iptables/nftables 分支或明确提示手动放行。
