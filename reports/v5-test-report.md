# sing-box 多协议安装脚本 v5 真机测试报告

- **脚本**：`~/workspace/sing-box/sing-box-manager-v5.sh`（v5.0.0，67,435 字节，sha256 `6bff7cb3b6dff2cd2cbecca7b6fc0de319fac3677012a7076422924883196319`，2028 行）
- **测试机**：InstaBox free-machine（Debian 13 trixie，x86_64，公网 IP 85.195.114.34，SSH 经 `~/bin/ssh-instabox`）
- **测试时间**：2026-12-06 21:47–22:15（UTC，机器时间 Dec 06 21:47–22:15）
- **结论先行：v5 不能上生产，比 v4 更差。** v4 是 14/16 入站可部署、选择性中转可用；v5 是 12/16 入站可部署，且**安装路径本身就是断的**（Debian 官方仓库根本没有 sing-box 包）、**自带模板配置在 1.14 上非法**（服务起不来）、**中转路由系统经菜单操作永远不生效**（全部中转和选择性中转都是静默直连）、**中转删除永远失败还谎报成功**。另有一个贯穿全脚本的系统性问题：`die()` 只 `return 1` 且全脚本只有 `set -u`、没有 `set -e`，导致几乎所有错误路径都继续往下跑、打印"部署完成"、写客户端信息、开防火墙——报错信息不可信。
- **注意**：ChatGPT 声称 v5 是 2453 行、SHA-256 `06496cc1…`，与提取到的文件（2028 行、上述 sha256）对不上。测试的就是提取到的这个 2028 行文件，原样测试，未补行数、未改脚本。

## 1. 测试环境与方法

- 测试前快照：监听端口 22（sshd）、80/8081（团队主页 nginx）、8080（NetCommand Pro nginx）、5901（Xvnc）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200，团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；未装 sing-box。测试全程没动 NetCommand Pro 容器、团队主页 nginx 和上述端口。
- 菜单操作用 stdin 喂选项（管道方式）；TLS 协议用 openssl 自签证书（域名 test.example.com，SAN，365 天），只用于本次测试；测试 CA 装进系统证书库（供 Naive 客户端用）。
- 端到端客户端测试在测试机本机跑（本 VM 出口会拦截到 85.195.114.34 的出站 TCP，无法直连测试机），客户端为 sing-box 1.14.8 二进制 + libcronet.so。测试用的 UUID/密码/密钥全是临时生成，清理时已删。
- **脚手架（为绕过 P0 级阻塞、测到脚本其余部分而做的环境准备，均未改脚本本身，见 Bug 清单）**：
  1. 脚本自带安装失败后，手工从 GitHub Release 下载 `sing-box_1.14.8_linux_amd64.deb` 安装（二进制在 `/usr/bin/sing-box`）；又手工建了 `/usr/local/bin/sing-box` 软链接（脚本的 `BIN` 指向这里）。
  2. 用脚本自己的 `init_config`（回答 y 覆盖 deb 默认配置）+ `create_service` 写配置和 systemd 单元；再手工把配置里的 `dns` 出站及对应 DNS 规则删掉（否则服务起不来，见 Bug 3），其余与 v5 模板一致。
  3. 手工加了一个正确的 VMess 入站（10086，UUID `11111111-2222-3333-4444-555555555555`，无 `security` 字段）当中转测试的目标；手工给 TUIC 入站补了 `"tls":{"alpn":["h3"]}`（见 Bug 13）；每次 `ask_tls` 复制证书后手工 `chown root:root`（见 Bug 14）。
  4. 中转路由测试中，有两组规则是手工写的正确规则（用于证明"规则写对了中转本身是通的、且不死循环"，见 §5）。
- **环境异常记录**：测试开始时 `/etc/sing-box/config.json` 已存在（501 字节，结构与 v5 模板完全相同）；v4 报告称已彻底清理且 dpkg.log 显示 v4 测试于 20:29 已 purge，该文件的来源无法确认；不影响本次结论（安装测试阶段已被 `init_config` 覆盖）。

## 2. 启动与安装

| 步骤 | 结果 |
|---|---|
| 原版脚本启动 | ✅ 正常。`require_system` 只剩 `local VERSION`（v4 Bug 1 已修），`PRETTY_NAME` 用 `${PRETTY_NAME:-}` 保护，无需打补丁。 |
| 安装 sing-box（菜单 1） | **失败（P0，新 bug，Bug 1）**。`apt-get install -y sing-box` 报 `E: Unable to locate package sing-box`——Debian 13 官方仓库根本没有 sing-box 包；脚本里也没有任何地方配置 sagernet 仓库（v4 用的是 deb.sagernet.org）。脚本如实报错、没有谎报成功（`[错误] 安装 sing-box 失败`），但安装功能整体不可用。 |
| BIN 路径（Bug 2） | 即使装上，脚本的 `BIN=/usr/local/bin/sing-box`，而 deb 装到 `/usr/bin/sing-box`，`require_installed` 会一直报"尚未安装"。 |
| v5 自带模板（Bug 3） | `init_config` 写的模板含 `{"type": "dns", "tag": "dns-out"}` 出站 + `{protocol: dns, outbound: dns-out}` 规则；`sing-box check` 直接报错 `outbounds[2]: dns outbound is deprecated in sing-box 1.11.0 and removed in sing-box 1.13.0, use rule actions instead`。服务陷入 crash-loop（`Restart=on-failure` 每 3 秒重启一次）。v4 的 Bug 3 是 DNS 服务器旧格式，v5 修了格式、换了个新的非法项，模板仍然起不来。 |
| restart_service 误报（Bug 6） | 模板非法导致 crash-loop 期间，`restart_service` 仍返回成功（`systemctl is-active --quiet` 对 `activating` 状态也返回 0，且正好撞上进程短暂存活窗口）。前 5 个 TLS 入站部署时都"报成功"，实际服务一直在重启循环里。后续快速连续重启还触发 systemd 启动速率限制（`StartLimitBurst`），服务进入 `failed (start-limit-hit)`，配置明明合法也起不来；脚本没有任何 `reset-failed` 处理。 |

## 3. 入站部署（16 个：12 成功，4 失败）

部署后逐个验证：`sing-box check` 通过、服务 running、端口在监听。

| 协议 | 端口 | 部署 | 备注 |
|---|---|---|---|
| VLESS + Reality | 443 | ✅ | 但 Reality 服务端私钥写进 client-info.txt（Bug 18） |
| VLESS + WS + TLS | 8443 | ✅ | 证书在 `/etc/sing-box/certs/`（位置已修），但属主错误导致首次启动失败，见 Bug 14 |
| VMess TCP | 10086 | ❌ | `users[0].security` 不是合法字段（Bug 4） |
| VMess + WS + TLS | 8447 | ❌ | 同上（Bug 4） |
| Trojan | 8444 | ✅ | 密码自动生成 |
| Shadowsocks（默认方法） | 8388 | ❌ | 默认 2022-blake3-aes-256-gcm + 16 位自动密码 → `bad key`（Bug 15）；改方法 4（aes-128-gcm）后 ✅ 部署成功 |
| Hysteria2 | 8445 UDP | ✅ | |
| SOCKS5 | 1080 | ✅ | |
| HTTP | 18080 | ✅ | 未用默认 8080（已被 NetCommand Pro 占用） |
| Mixed | 2080 | ✅ | |
| AnyTLS | 9443 | ✅ | |
| TUIC | 8446 UDP | ⚠️ 先失败后成功 | 首次部署因证书权限（Bug 14）重启失败被回滚；修权限后部署成功，但端到端失败，见 §4/Bug 13 |
| WireGuard Endpoint | 51820 | ❌ | `generate wireguard-keypair` 不是合法子命令（Bug 10），正确命令是 `wg-keypair`；且失败后仍打印"部署完成" |
| Naive | 9444 | ⚠️ 先失败后成功 | 首次因证书权限重启失败被回滚；修权限后成功 |
| ShadowTLS | 8448 | ❌ | 入站含非法 `tls` 字段（Bug 16） |
| Snell | 6160 | ✅ | 显示已改为真实版本 v5（v4 Bug 12 已修） |

**TLS 证书问题（Bug 14，P1）**：`ask_tls` 用 `cp -a` 把证书拷到 `/etc/sing-box/certs/`，完整保留了源文件属主（测试证书是 user 用户建的，私钥 600）；而脚本自带的 systemd 单元设了 `CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW`（没有 `CAP_DAC_OVERRIDE`），root 服务进程读不到别的用户 600 的私钥 → `read key: open .../key_*.pem: permission denied` → 服务起不来。每次新增 TLS 入站都会拷一份新的 user 属主私钥，问题反复出现；手工 `chown root:root` 后服务恢复。修法：复制后 `chown root:root` + `chmod 600`，或不用 `cp -a`。

**防火墙**：✅ 已修。`firewall_open` 有 nftables/iptables 分支；本机无 ufw/firewalld，走 iptables，TCP 和 UDP 规则都真实写入（共 17 条，如 8443/tcp、8445/udp、8446/udp、51820/udp 均可查到）。

**`die()` 不退出导致的"假成功"（Bug 8，系统性 P1）**：`die(){ error "$*"; return 1; }` 且全脚本只有 `set -u`、没有 `set -e`。`add_inbound` 里 `sing-box check` 失败后，代码继续往下走：`mv` 报错（临时文件已被删）、照样写 client-info、照样开防火墙、照样打印 `[成功] 配置安全写入完成`，外层函数再打印"XX 部署完成" + 客户端链接。VMess、SS、WireGuard、ShadowTLS 四次失败部署全部如此。本报告 §5、§6 里的中转添加、中转删除、空密码也都是同一病根。所有"成功"字样在 v5 里都不可信，必须以 `ss` / `sing-box check` / 配置文件为准。

## 4. 端到端连通测试（已部署的 12 个全部通过）

客户端在测试机上，逐个协议走代理取 `http://example.com`（要求 `http=200`）并取 `http://api.ipify.org`（要求出口 `85.195.114.34`）。

| 协议 | 结果 | 备注 |
|---|---|---|
| VLESS Reality 443 | ✅ 200 / 85.195.114.34 | |
| VLESS WS+TLS 8443 | ✅ | |
| Trojan 8444 | ✅ | |
| Shadowsocks aes-128-gcm 8388 | ✅ | 仅方法 4 可用；默认方法部署失败，见 Bug 15 |
| Hysteria2 8445 | ✅ | |
| SOCKS5 1080 | ✅ | |
| HTTP 18080 | ✅ | |
| Mixed 2080（socks 模式） | ✅ | |
| Mixed 2080（http 模式） | ✅ | |
| AnyTLS 9443 | ✅ | |
| TUIC 8446 | ⚠️ 手工补 alpn 后 ✅ | 部署出的配置缺 `tls.alpn: ["h3"]`，客户端报 `tls: server did not select an ALPN protocol`、代理返回 502；手工在服务端配置加 `alpn: ["h3"]` 后 200（Bug 13，v4 的 TUIC 是通的，属 v5 回退） |
| Naive 9444 | ✅ | 客户端需装测试 CA（Naive 不接受 `tls.insecure`）+ 二进制旁放 libcronet.so |
| Snell 6160 | ✅ | 客户端 version 只能填 4 或 6（服务端 version 5 对应客户端 4；填 5 时客户端配置校验不通过，与 v4 结论一致） |

未部署的 4 个（VMess TCP、VMess WS+TLS、WireGuard、ShadowTLS）无端到端可测。

## 5. 中转 / 落地场景

测试前手工加了一个正确的 VMess 入站（10086，见 §1 脚手架）当中转目标；7 个中转全部指向本机入站（同机落地场景）。

### a) 中转出站创建（7 个：5 成功，2 失败）

| 中转 | 目标 | 结果 |
|---|---|---|
| VLESS `relay-vl` → Reality 443 | 127.0.0.1:443 | ❌ `initialize outbound[2]: uTLS is required by reality client`——中转 VLESS 的 Reality 配置缺 `utls`（Bug 9）；失败后仍打印"已添加"（Bug 8） |
| VMess `relay-vm` → VMess 10086 | 127.0.0.1:10086 | ✅ |
| Trojan `relay-tj` → Trojan 8444 | 127.0.0.1:8444 | ✅，存入密码干净（无前导换行） |
| Shadowsocks `relay-ss` → SS 8388 | 127.0.0.1:8388 | ✅（方法选 4 aes-128-gcm，与目标一致），密码干净 |
| Hysteria2 `relay-hy` → Hysteria2 8445 | 127.0.0.1:8445 | ✅，密码干净 |
| SOCKS5 `relay-sk` → SOCKS 1080 | 127.0.0.1:1080 | ✅（出站已写入配置），但本次添加触发了 systemd 启动速率限制，重启失败、服务进入 `failed (start-limit-hit)`；配置本身无问题，`reset-failed` 后恢复（Bug 6） |
| WireGuard `relay-wg-*` → 127.0.0.1:51820 | 127.0.0.1:51820 | ❌ 生成配置的 jq 引用了未定义变量 `$peer_host`（传参叫 `--arg addr`，程序里写 `$peer_host`）→ `jq: error: $peer_host is not defined` → 对象为空 → 后续三步校验接连报错、临时文件不存在（Bug 11）；另自动生成私钥用的也是错误的 `wireguard-keypair` 子命令（Bug 10） |

**带密码的中转认证（v4 P0 已修）**：✅ 配置文件里 4 个带密码中转存入的密码全部干净，无前导 `\n`（Trojan `XTFMfNwC5xKm0DkT`、SS `hWeNFSUCbuSmtm2P`、Hysteria2 `E5iLjOcY2Q3GC3kU`、SOCKS `SocksPass1`）。`ask_password_required` 把 `echo` 改到 stderr 的修法有效。

### b) 路由策略：全部中转 / 选择性中转 / 直连——经菜单操作全部静默失效（P0，Bug 5）

这是本次最严重的发现。`relay_commit_policy` 生成的规则是错的，且状态文件谎报已生效：

**全部中转（首次启用）**：菜单切"全部入站走中转"后，生成的规则是：

```json
[{"inbound":[],"action":"route","outbound":"direct"},{"outbound":"relay-vm"}]
```

第一条 direct 规则的 `inbound` 是**空数组**——在 sing-box 里空数组匹配所有入站，于是所有流量走 direct，第二条中转规则永远匹配不到。实测：经 http-18080 发 10 个请求全部 200，但到 VMess 入站（10086）的连接数是 **0**（TIME_WAIT 0、ESTABLISHED 0），中转一分流量没拿到；状态文件却写 `{"active": 1, "mode": "all", "outbound": "relay-vm"}`。

根因在 `relay_local_target_inbounds`（约第 1750 行）：它从 `.route.rules` 里找 `relay-*` 出站来反查本机入站；但首次切策略时规则还是空的，根本找不到任何中转 → `local_tags=[]` → 生成了全匹配的 direct 规则。正确做法应从 `.outbounds` 里找 `relay-*` 出站。

**选择性中转**：同样失效。切"按入站 tag 指定中转"（选 http-18080 走 relay-vm）后规则变成：

```json
[{"inbound":["vmess-10086"],"action":"route","outbound":"direct"},
 {"inbound":[],"action":"route","outbound":"direct"},
 {"inbound":["http-18080"],"action":"route","outbound":"relay-vm"}]
```

第二条是上次提交残留的 `{inbound: [], direct}`"毒规则"：提交时只过滤掉旧的 `relay-*` 规则、**不清理旧的 direct 规则**，旧规则一直累积（直连模式提交后规则里已有 3 条 direct，其中两条重复、一条全匹配）。全匹配的 direct 规则排在中转规则前面，中转规则不可达。实测：10 个请求 0 次中转。

**直连模式**：规则正确（全部 direct），但毒规则和重复规则继续累积。

**对照验证（手工写正确规则）**：把规则手工写成 `[{inbound:[vmess-10086], direct}, {inbound:[http-18080], outbound: relay-vm}]` 后，选择性中转 10 个请求恰好产生 10 次 VMess 跳转、全部 200；再手工写成全量模式的正确规则（direct 排除全部 6 个本机落地入站 + `{outbound: relay-vm}`）后，20 个请求恰好 20 次跳转、负载 0.01。结论：**中转出站本身是好的、direct 优先排除的设计也能防死循环，坏的是生成规则的代码**。v4 的死循环（25 秒 2 万次连接）在 v5 里"消失"只是因为中转根本没生效。

### c) 落地节点模式——通过（有瑕疵）

菜单 5 回答 y 后正常打印本机出口 IP（因 Bug 17 的 `public_ip` 故障显示为空）、已部署入站列表、client-info 内容，`[成功] 落地节点模式已启用`。功能上就是信息展示，无路由改动。

### d) 删除中转——全部失败还谎报成功（P1，Bug 7）

- 删未使用的 `relay-sk`：打印 `[成功] 已删除中转出站 relay-sk，相关路由规则已同步清理`，但配置里 `relay-sk` 还在。
- 删正在使用的 `relay-vm`（规则正引用它）：同样打印成功，配置里 `relay-vm` 和引用它的规则都还在。
- 根因：`relay_delete` 的 jq 因运算符优先级写错，`map` 作用到了整个配置对象上：`jq: error (at /etc/sing-box/config.json:299): Cannot index array with string "tag"`（jq exit 5），临时文件是空的；随后 `sing-box check` 报空文件、die 不退出、继续 `mv`（报错）、同步状态、重启（旧配置，成功）→ 打印成功。**没有任何中转能被删掉**。v4 的 Bug 6（在用中转删不掉）没修好，反而恶化成"删什么都删不掉还说删掉了"。本地验证：把 jq 改成 `|=` 形式后一次成功，正确删掉 relay-sk、其余保留。
- 删除保护 ✅：删 `direct` 正确拒绝：`[错误] 拒绝删除非中转对象：direct（仅 relay- 出站与 relay-wg- Endpoint 可删除，direct 和服务端 WireGuard 均受保护）`。

## 6. 菜单 EOF 与无效输入

| 测试 | 结果 |
|---|---|
| 主菜单 stdin EOF（`< /dev/null`） | ✅ 立即干净退出，exit 0（v4 Bug 7 菜单部分已修） |
| 中转菜单 EOF（输入 `6` 后 EOF） | ✅ 0.035 秒退出，exit 0，无循环 |
| 协议菜单 EOF | ✅ 同上机制（`read` 失败即 return），未单独测但代码同款 |
| 错误端口后 EOF（`2 → 7 → 99999 → EOF`） | ⚠️ 未死循环但行为错：`ask_port` 在 EOF 时静默用默认值（1080）继续往下跑，而不是中止；随后各步陆续撞上 EOF 才退出（Bug 20） |
| 错误 UUID 后 EOF（中转 VMess，UUID 填 `not-a-uuid` 后 EOF） | ❌ **死循环（P1，Bug 12）**：`ask_uuid_required` 的 `while true; read || die` 在 EOF 时每轮瞬间失败，15 秒打印 330,187 次"UUID 格式不正确"，被 timeout 杀掉 |
| EOF 卡在 `ask_host` | ❌ 死循环：10 秒内 619 次"地址格式不正确"（每轮调一次 python3 ipaddress，较慢），仍在循环中被打断 |
| EOF 卡在 `ask_port_no_default` | ❌ 死循环：10 秒 347,463 次"请输入 1–65535 的有效端口" |
| 中转 Trojan 空密码 | ❌ **空密码照样部署（P1，Bug 8 的安全后果）**：打印 `[错误] 密码不能为空`，随后继续建出站，配置里多了一个密码为空的 `relay-emptypass`，并打印"已添加" |
| 错误 shortId / 错误域名 | 未单独测；`ask_short_id` / `ask_domain` 与 `ask_port` 同款（EOF 时用默认值继续），`ask_domain` 靠默认值逃出循环 |

## 7. Bug 清单

| # | 级别 | 问题 | 根因 / 位置 | 证据 |
|---|---|---|---|---|
| 1 | P0 | 安装永远失败：Debian/Ubuntu 官方仓库没有 sing-box | `install_singbox`（约 432 行）只跑 `apt-get install -y sing-box`，全脚本无 sagernet 仓库配置 | `E: Unable to locate package sing-box`（Debian 13 trixie） |
| 2 | P0 | `BIN` 路径与 deb 安装位置不符 | `BIN=/usr/local/bin/sing-box`（12 行），deb 装到 `/usr/bin/sing-box` | `ls /usr/local/bin/sing-box` 不存在；`require_installed` 永远失败 |
| 3 | P0 | 自带模板配置在 1.14 上非法，服务起不来 | `init_config` 模板含 `dns` 出站（1.13 已移除）+ 对应 DNS 规则 | `sing-box check`：`dns outbound is deprecated in 1.11.0 and removed in 1.13.0`；服务 crash-loop |
| 4 | P0 | VMess 入站（TCP 与 WS+TLS）永远部署失败 | `add_vmess` / `add_vmess_ws_tls` 把 `security` 写进 `users[0]`，1.14 无此字段 | `inbounds[1].users[0].security: json: unknown field "security"` |
| 5 | P0 | 全部中转/选择性中转经菜单操作静默失效 | `relay_local_target_inbounds` 从 `.route.rules`（首次为空）而非 `.outbounds` 取中转；提交不清理旧 direct 规则，`{inbound: []}` 毒规则累积且排在中转规则前 | 10 请求 0 次中转（TIME_WAIT 0）；规则 JSON 见 §5b；手工正确规则则 10 请求 10 跳 |
| 6 | P0 | `restart_service` 对 crash-loop 的服务报成功；快速连续重启触发 systemd 速率限制致服务 failed | `systemctl is-active --quiet` 对 `activating` 也返回 0；无 `reset-failed`、无等待确认进程存活 | 前 5 个 TLS 入站"报成功"时服务在 crash-loop；中转批量添加后 `failed (start-limit-hit)`，配置合法也起不来 |
| 7 | P1 | 中转删除永远失败还谎报成功 | `relay_delete` 的 jq 运算符优先级错，`map` 作用到整个对象（`Cannot index array with string "tag"`，jq exit 5）；`die()` 不退出，后续照常打印成功 | 两次删除均打印成功、配置原封不动；本地 `\|=` 版 jq 一次成功 |
| 8 | P1 | 系统性：`die()` 不退出 + 无 `set -e`，错误路径全部"假成功" | `die(){ error "$*"; return 1; }`（30 行），全脚本只有 `set -u`（7 行） | VMess/SS/WG/ShadowTLS 失败部署、VLESS/WG 中转失败、删除失败、空密码部署全部打印成功 |
| 9 | P1 | VLESS 中转出站永远建不出来 | 中转 VLESS 的 Reality 配置缺 `utls` | `initialize outbound[2]: uTLS is required by reality client` |
| 10 | P1 | WireGuard 服务端 Endpoint 永远部署失败 | 用了不存在的子命令 `generate wireguard-keypair`（1.14 正确的是 `wg-keypair`；错命令还 exit 0 只打印 usage） | `生成 WireGuard 密钥对失败` → `missing private key`；手工跑 `wg-keypair` 正常出密钥对 |
| 11 | P1 | WireGuard 中转 Endpoint 永远建不出来 | 生成出站的 jq 传参是 `--arg addr`，程序里却写 `$peer_host` | `jq: error: $peer_host is not defined`；对象为空，后续三步校验接连报错 |
| 12 | P1 | `ask_*` 输入循环在 stdin EOF 时 busy 死循环 | `ask_uuid_required` / `ask_host` / `ask_port_no_default` 都是 `while true; read || die`，`die` 不退出 | UUID：15 秒 330,187 次警告；host：10 秒 619 次；port：10 秒 347,463 次；均被 timeout 杀掉 |
| 13 | P1 | TUIC 入站缺 TLS ALPN h3，端到端失败 | TUIC 入站的 `tls` 未设 `alpn` | 客户端 `tls: server did not select an ALPN protocol`，代理 502；手工补 `alpn: ["h3"]` 后 200 |
| 14 | P1 | TLS 证书复制后权限错误，服务无法启动 | `ask_tls` 用 `cp -a` 保留源文件属主（user 600 私钥）+ systemd 单元 `CapabilityBoundingSet` 不含 `CAP_DAC_OVERRIDE` | `read key: open .../key_*.pem: permission denied`，服务 crash-loop；`chown root:root` 后恢复；每次新增 TLS 入站都会重现 |
| 15 | P1 | Shadowsocks 默认方法永远部署失败 | 密码永远是 `rand_password` 的 16 位字母数字（821 行，无提示、不让用户输），默认方法 2022-blake3-aes-256-gcm 要求 32 字节 base64 密钥 | `initialize inbound[3]: bad key`；手工给合法 44 位 base64 密钥则校验通过；方法 4（aes-128-gcm）+ 自动密码可部署 |
| 16 | P1 | ShadowTLS 入站永远部署失败 | 入站 JSON 含 1.14 没有的 `tls` 字段；密码也是 `rand_password`（1153 行，无提示，用户输入的密码会漏到菜单成"无效选项"） | `inbounds[10].tls: json: unknown field "tls"` |
| 17 | P1 | `public_ip()` 引用未定义的 `PUBLIC_IP_CACHE`，所有链接/信息里的服务器地址为空 | 222 行 `[[ -n $PUBLIC_IP_CACHE ... ]]`，该变量全脚本无定义；`set -u` 下报错，`$(...)` 捕获为空 | `vless://uuid@:443`、`"add": ""`、`服务器：`空白、落地模式"本机出口 IP："空白 |
| 18 | P2 | Reality 服务端私钥写进 client-info.txt | `add_vless_reality` 传给 `save_client_info` 的文本含 `Reality 私钥` | client-info.txt 可见完整服务端私钥（客户端只需要公钥）；失败部署的 VMess/SS 条目也残留在文件里 |
| 19 | P2 | 证书文件时间戳复用致孤儿文件 | `ask_tls` 用 `date +%s` 命名，同秒多次添加互相覆盖、失败回滚后证书文件残留 | `/etc/sing-box/certs/` 里 3 对证书只有 1 对被引用 |
| 20 | P2 | `ask_port` / `ask_domain` 在 EOF 时静默用默认值继续 | `read || die` 后取 `${value:-$default}`，未区分"用户留空"与"stdin 结束" | 错误端口后 EOF 仍继续走默认端口 1080 |

**已确认修好的（v4 问题，v5 验证通过）**：启动即崩（PRETTY_NAME，Bug 1 旧）、SS `network` 列表、Snell 显示真实版本、中转密码前导换行、菜单 EOF 退出、证书放 `/etc/sing-box/certs`、防火墙 iptables 分支、状态文件 jq 生成+原子替换、`run_action` 不用子 shell、落地模式可用。
**代码上修了但真机无法验证的**：WG peer `address` 字符串 + `port`（中转 WG 的 jq 先报错，到不了校验；服务端 WG 的密钥生成先报错）。
**本地发现、未重验**：`ask_domain` 有两处完全相同的重复定义（无害）；提取文件 2028 行 vs ChatGPT 声称 2453 行、SHA-256 `06496cc1…` 对不上。

## 8. 与 v4 的对比

| 维度 | v4 | v5 |
|---|---|---|
| 安装 | 能装（sagernet 源），但报成功服务没起 | **装不上**（无此包） |
| 自带模板 | DNS 旧格式非法 | **DNS 出站非法**（换了个非法项） |
| 入站部署 | 14/16 | **12/16**（VMess×2、WG、ShadowTLS 失败；SS 默认方法失败） |
| 端到端 | 14/14 已部署的通过 | 12/12 已部署的通过（TUIC 需手工补 alpn） |
| 选择性中转 | 通过 | **静默失效** |
| 全部中转+同机落地 | 死循环（P0） | **不死循环，但也不中转**（静默直连） |
| 中转删除 | 在用的删不掉（报校验失败） | **什么都删不掉，还谎报成功** |
| 密码中转认证 | 全败（前导换行） | ✅ 已修 |
| 菜单 EOF | 死循环 | ✅ 已修（菜单层） |
| 新增问题 | — | `die()` 假成功遍地、ask_* EOF 死循环、证书权限、WG 两处新错、TUIC 回退 |

## 9. 卸载与清理验证（全部完成）

- 脚本自带卸载（菜单 7，输入 `y` 确认）：服务停止、单元删除、`/etc/sing-box` 与 `/var/lib/sing-box-manager` 删除、包进入 `rc` 状态；打印 `[成功] 已卸载 sing-box`（这次是真的）。
- 手动清理：`apt-get purge -y sing-box`（`dpkg-query: no packages found matching sing-box`）；删 `/usr/local/bin/sing-box` 软链接；删 17 条测试 iptables 规则（TCP 443/10086/8388/1080/18080/2080/6160/8443/8444/8447/8448/9443/9444，UDP 8445/8446/51820）；删测试 CA `/usr/local/share/ca-certificates/test-example-com.crt` 并 `update-ca-certificates --fresh`；删 `/tmp/v5test` 全部内容（脚本、日志、客户端、证书、.deb、临时配置）及 `/tmp/config.*`。
- 最终验证：全盘 `find` 无 sing-box 残留文件；无 sagernet apt 源；`ss` 监听端口恢复基线（22、80、8080、8081、5901，无任何测试端口）；NetCommand Pro `https://8080-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；团队主页 `https://8081-agrcn5ahcg23wlyndr6uuubhrm.instabox.tech` = 200；剩余 1 条 iptables ACCEPT 只是 INPUT 链默认策略（`-P INPUT ACCEPT`），非规则。

## 10. 给 v6 的修复建议（按优先级）

1. **先修安装**：恢复 sagernet APT 源配置（或改走 GitHub Release .deb/tarball 安装），并把 `BIN` 改成与安装方式一致的路径（deb 是 `/usr/bin/sing-box`）；安装后必须校验服务真的起来。
2. **修模板**：删 `dns` 出站与 `{protocol: dns, outbound: dns-out}` 规则（1.13 已移除，改用规则动作）；每次改模板后必须在 1.14 上跑 `sing-box check` + 实际起服务验证。
3. **修 `die()`**：要么加 `set -e`，要么把 `die` 改成 `exit 1`（至少在所有"失败即应停"的位置）。这是 v5 最多假成功的总根因，不修它别的修了也测不出来。
4. **修路由生成**：`relay_local_target_inbounds` 从 `.outbounds` 取 `relay-*` 出站；`relay_commit_policy` 每次提交先删掉旧的 direct 优先规则（不能只滤 `relay-*`）；`local_tags` 为空时不要生成 `{inbound: []}` 的 direct 规则（应直接不生成该条）；提交后用 `ss`/连接计数实测中转真的生效，不要只看状态文件。
5. **修 `relay_delete` 的 jq**：用 `|=` 形式（`.outbounds |= map(select(.tag != $tag)) | .route.rules |= map(select(.outbound != $tag))`），本地已验证一次成功；删完用配置文件复核，不要只信成功文案。
6. **修协议字段**：VMess 去掉 `users[].security`；ShadowTLS 去掉 `tls` 字段；TUIC 的 `tls` 加 `alpn: ["h3"]`；VLESS 中转加 `utls: {enabled: true, fingerprint: chrome}`。
7. **修 WireGuard 两处**：`generate wireguard-keypair` → `generate wg-keypair`（服务端与中转自动生成两处）；中转 WG 的 jq 里 `$peer_host` → `$addr`（与 `--arg addr` 对上）。
8. **修 Shadowsocks 密码**：按方法生成对应长度的密钥（2022-blake3-aes-256-gcm 要 32 字节 base64），或改为提示用户输入；默认方法必须能一次部署成功。
9. **修证书权限**：`ask_tls` 复制后 `chown root:root` + `chmod 600` 私钥（或不用 `cp -a`）；或把服务单元的 `CapabilityBoundingSet` 补上 `CAP_DAC_OVERRIDE`。
10. **修 `public_ip`**：定义 `PUBLIC_IP_CACHE`（如 `/var/lib/sing-box-manager/public_ip.cache`）或用 `${PUBLIC_IP_CACHE:-}`；所有链接必须带真实服务器地址才能用。
11. **修输入循环**：所有 `ask_*` 的 `read` 失败（EOF）时直接退出/返回错误，不要 `while true` 空转；`ask_port`/`ask_domain` 的 EOF 不要静默用默认值。
12. **修 `restart_service`**：重启后等待 2–3 秒再查状态，要求 `ActiveState=active` 且 `NRestarts` 不增长才算成功；重启前 `systemctl reset-failed`，避免速率限制误伤；或给单元加 `StartLimitIntervalSec`/`StartLimitBurst`。
13. **修信息泄露与残留**：Reality 私钥不要写进 client-info.txt；失败部署不要写 client-info、不要开防火墙、不要打印"部署完成"；`ask_tls` 的证书文件名加随机后缀避免同秒覆盖；卸载时清理 iptables 规则。
14. **回归测试清单（v6 交回后必跑）**：安装→模板 `check` + 服务 active；16 入站逐个部署+端到端；7 中转创建；全部/选择性/直连三场景各跑 10 请求并数中转跳数（不能只看 200）；在用/未用中转删除；direct 删除拒绝；EOF 与空密码；证书权限（服务重启后仍 active）。
