# Muse 对 v4 真机测试报告的复核（接管 Claude 的审核工作）

- 复核人：Muse（Linda 2026-12-07 05:13 决定不等 Claude，由 Muse 接管审核）
- 复核对象：v4-test-report.md（InstaBox 免费机真机测试）+ sing-box-manager-v4.sh（2268 行）
- 方法：逐项对照 v4 脚本原文核对报告里的行号、代码和根因；复核报告第 8 节修复建议；补充报告未列出的问题。
- 结论：报告第 6 节 12 个 bug 的根因分析基本属实（逐项见下），第 8 节 7 条修复建议方向正确，但有一处建议需要换更稳妥的做法，另有 4 个报告未列出的问题必须一并修进 v5。

## 一、逐项核对（报告第 6 节）

| Bug | 结论 | 核对依据（v4 原文） |
|---|---|---|
| 1 P0 启动即崩 | ✅ 属实 | 第 68 行 `local ID PRETTY_NAME VERSION VERSION_ID NAME` 后 `source /etc/os-release`，PRETTY_NAME 成了函数局部变量；第 2198 行 main_menu 在 `set -Euo pipefail`（set -u）下读全局 PRETTY_NAME，必报 unbound variable。修法同意报告：只保留 `local VERSION`。 |
| 2 P0 安装报成功但服务没起 | ✅ 属实 | install_singbox（约 630 行）调 `restart_service` 后不检查返回值，直接打印成功；init_config（709 行）只在配置文件不存在时写模板，deb 自带的默认配置（含占 8080 的 SS 入站）会被保留。v5 必须：安装时强制覆盖写自家模板，并检查 restart 返回值。 |
| 3 P0 模板 DNS 旧格式 | ✅ 属实 | init_config 模板里 DNS 是 `{"tag": "manager-local-dns", "address": "local"}`，没有 `type` 字段，1.14 已移除旧格式。改成 `{"tag": "manager-local-dns", "type": "local"}`。 |
| 4 P0 中转密码带前导换行 | ✅ 属实 | ask_password_required（553 行）：`read -r -s` 后有一个空 `echo`（给 TTY 换行用），函数在 `$(...)` 里被调用时，这个换行成了捕获值的首字符。修法：删掉那个空 `echo`（密码回显换行不需要输出到 stdout；如需换行写到 stderr）。顺带检查所有 ask_*：ask_uuid_required 没有这个问题；但凡是 `$(...)` 里调用、且函数体内有不输出到 stderr 的 echo，都要查。 |
| 5 P0 全部中转+同机落地死循环 | ✅ 属实，修复做法需改 | relay_commit_policy（1817 行）all 模式生成 `[{inbound:[], action:"route", outbound:$outbound}]`，inbound:[] 匹配所有入站，包括落地入站自身，死循环成立。报告第 8 节建议"按目标端口反查入站 tag 排除"——这个做法脆弱（端口可能变、一个入站可能多端口、UDP/TCP 同端口不同协议）。更稳妥的做法：在中转规则之前加一条优先规则，精确匹配落地入站的 tag（按中转出站的目标地址/端口反查到的入站 tag），action 为 route 到 direct；并且当目标是本机端口时在部署中转出站时就明确警告。v5 按这个做法修。 |
| 6 P1 在用中转删不掉 | ✅ 属实（v3 已指出，v4 没修） | relay_delete（1772 行）的 jq 只删 `.outbounds` 和 `.endpoints`，不删 `.route.rules` 里引用该出站的规则；随后 `$BIN check` 临时配置报 outbound not found，删除中止，`relay_commit_policy "direct"` 永远走不到。修法同意报告：同一次 jq 里连路由规则一起删，删完再同步状态文件，只重启一次。 |
| 7 P1 菜单 EOF 死循环 | ✅ 属实 | run_action（约 2110 行）用子 shell `( "$fn" "$@" )` 跑菜单函数；main_menu/relay_menu 的 `read -r -p` 在 stdin 到 EOF 时失败不退出，choice 为空 → warn 无效选项 → sleep 1 → 死循环。修法：read 失败直接退出菜单循环；run_action 不要用子 shell（至少菜单函数不要走子 shell，避免 stdin 缓冲丢行）。 |
| 8 P1 Shadowsocks 部署失败 | ✅ 属实 | 第 1025 行 `network:"tcp,udp"` 是字符串，sing-box 要求列表。改成 `["tcp","udp"]` 或省略。 |
| 9 P1 WireGuard Endpoint 部署失败 | ✅ 属实 | add_wireguard（1253 行起）：peer 对象里 `address:($address \| split(" ") \| ...)` 是数组，`endpoint:$endpoint` 是 sing-box WireGuardPeer 不存在的字段；官方字段是 `address`（字符串）+ `port`（数字）。另：服务端私钥仍写进 client-info.txt（`PrivateKey = ${WG_PRIVATE_KEY}` 在 server_config 文本里），v4 声称已不展示，与代码不符，必须删掉。 |
| 10 P2 TLS 证书放 /tmp 读不到 | ✅ 属实 | systemd 单元有 `ProtectSystem=strict`（690 行）+ `PrivateTmp=true`（692 行），服务看不到 /tmp；`sing-box check` 在非沙箱下跑能通过，掩盖了失败。修法同意报告：证书默认放 `/etc/sing-box/` 下。另：部署 TLS 协议后，应在服务沙箱语义下复核一次 check（或直接看服务启动是否成功），不要只信 check。 |
| 11 P2 防火墙无 ufw/firewalld 时啥也不干 | ✅ 属实 | firewall_open 只有 ufw/firewalld 分支，无 iptables 分支，只警告。修法：补 iptables/nftables 持久化分支（用 iptables-persistent 或 nftables 规则文件），实在没有则明确提示手动放行并给出具体端口。 |
| 12 P3 Snell 显示 | ⚠️ 表述不准，问题存在 | 报告说"显示字符串写死 Snell v1"。实际代码（1419 行）是 `echo "Snell v${version} ..."`，不是写死的 v1；但 `version` 是用户菜单输入的 1/2（默认 1），而配置里 1 映射成 sing-box version 5、2 映射成 version 6。显示的版本号是菜单序号，不是真实协议版本。修法：显示映射后的真实版本（5/6）。 |

## 二、报告未列出的附加问题（v5 必须修）

1. **relay_commit_policy 覆盖全部路由规则**（1817 行，`.route.rules = (...)`）：用户手工加的路由规则会被清空。Claude 审 v3 时已指出，v4 仍未修。修法：只替换自己管理的规则（outbound 属于中转 tag 的规则），保留其他规则。
2. **状态文件仍是手写 echo JSON**（约 1845 行：`echo "{\"active\":true,...}" > "$RELAY_STATE_FILE"`）：v4 自查称"中转路由状态改用 jq 生成"，与代码不符；名称含引号会产生非法 JSON。修法：改用 `jq -n` 生成，先写临时文件再 mv；同时把状态文件位置保持在 /var/lib/sing-box-manager/（v4 这点做对了，别改回去）。
3. **relay_delete 只拦 direct**（1772 行）：用户输入 `wireguard-server` 会把服务端 WG Endpoint 一起删掉。修法：只允许删除 relay- 前缀的出站和 relay-wg- 前缀的 endpoint，服务端 WG 和 direct 一律不许删。
4. **v4 自查与代码不符的前科**：v4 宣称修掉的项里至少有两处代码里没修（relay_delete 路由清理、状态文件 jq 生成），另有行数宣称 1537 行、实际贴回 2268 行。v5 交稿时不要只信 ChatGPT 自查清单：必须逐项在 v5 脚本原文里 grep 核对（函数存在、无重复定义、关键行号的写法），核对结果写进回复。

## 三、对报告第 8 节修复建议的总体判断

- 7 条建议方向都正确，第 5 条（全部中转死循环）按第一节的修法改（优先加 direct 排除规则 + 本机目标警告，不要只按端口反查）。
- 补充：v5 修完后仍需真机复测，重点跑报告里的失败项（SS、WG Endpoint、全部中转、删除在用中转、菜单 EOF）和回归项（14 个已通过的入站、选择性中转、落地模式）。
- Claude 上次审核 v3 时"需真机确认"的结论：VMess transport 非法、WG Endpoint 写法、relay_delete 路由引用问题，均被真机证实；其余当时基于文档的判断没有发现被推翻的。
