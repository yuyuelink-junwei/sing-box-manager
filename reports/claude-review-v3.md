# Claude 对 sing-box-manager-v3.sh 的代码审核报告

来源：Claude（claude.ai，Sonnet 5.5），对话 https://claude.ai/chat/7a8520d9-817f-4b91-8953-3723b92e70da
审核对象：sing-box-manager-v3.sh（v3.0.0，1865 行，ChatGPT 贴回文本；ChatGPT 称源文件 1371 行，行数对不上）
审核方式：bash -n、逐行通读、沙箱小实验、核对 sing-box 官方文档。Claude 的沙箱没有 jq 和 sing-box 环境，因此"sing-box check 会报错"、路由推演等结论是基于官方文档和源码理解的逻辑推演，未实际执行，需在真机上确认。

**总体结论：不能直接上服务器。脚本现在连菜单都进不去，另有十余处会导致功能失败或状态损坏的问题。底层思路（jq 构造 JSON、先 sing-box check 再原子替换、备份）是对的，修完下面的 P0/P1 后才值得实测。**

## 一、Bash 语法与逻辑

bash -n 通过，但存在以下运行期错误：

| # | 严重度 | 位置 | 问题 |
|---|---|---|---|
| 1 | P0 | 第 1865 行 | 入口调用 main "$@"，但脚本只定义了 main_menu。实测 main: command not found，退出码 127。 |
| 2 | P0 | main_menu 第 1829 行 | 调用了 add_protocol_menu，全文没有定义。16 个 add_* 函数没有任何入口。菜单写"17 项"，实际只有 15 个代理入站加 1 个 WireGuard，数量也对不上，疑似文件被截断。 |
| 3 | P1 | die() 第 49 行 | die 只 return 1，不退出，行为取决于调用上下文。普通语句里配合 set -e 会杀掉整个脚本，输错一个选项就退出管理器。在 \|\|、if 上下文（如 relay_refresh_policy \|\| true）里 set -e 失效，die 之后代码继续执行。实测"仍然继续执行了"。第二种情况会让 relay_commit_policy 在 jq 失败后继续写状态文件。 |
| 4 | P1 | require_system 第 65 行 | source /etc/os-release 会覆盖脚本自己的 VERSION，实测变成 24.04.5 LTS，主菜单标题版本号显示错误。 |
| 5 | P2 | public_ip 第 179 行 | 总是在 $(...) 子 shell 里调用，PUBLIC_IP 缓存无效，每次都重新请求 ipify（失败时最长等 16 秒）。获取失败时还会把占位符 YOUR_SERVER_IP 写进链接和客户端信息。IPv6 地址也没加 []。 |
| 6 | P2 | ask_mtu（304）、ask_keepalive（346） | 0800 这类前导零在 (( )) 里被当八进制报错。keepalive 没有上限，--argjson keepalive 025 会让 jq 报非法 JSON。应统一用 $((10#$v))。 |
| 7 | P2 | ask_cidr_list（317） | 只校验形状，999.1.1.1/99 也能通过，且不支持 IPv6。ask_endpoint、ask_host 同样不支持 IPv6。 |
| 8 | P2 | 各处 read -r -p ... name/answer/proto | 这些变量没有 local，污染全局。add_relay_* 里的 tag 是死变量。 |
| 9 | P2 | 死代码 | ask_path（与 ask_ws_path 重复）、ask_user、ask_bool、WG_PORT、第一组 ask_uuid/ask_password 都没有被使用。 |
| 10 | P2 | install_singbox 第 454–458 行 | 提示"是否备份？"，回答 N 却是取消整个安装，语义矛盾。安装后只 enable 不 start，也没有重启服务。 |

### 关于 ask_uuid / ask_password 被定义两次

确认存在：第 385/391 行（允许空值自动生成）与第 1176/1185 行（强制输入）。

Bash 以后定义者为准：函数定义在脚本被读入时依次执行，第二组覆盖第一组。所以所有调用点（只有 add_relay_*，1225–1324 行）实际用的都是"强制输入"版本，这恰好是中转出站需要的行为。第一组是死代码。

现在不会出错，但是隐患：任何人把 ask_uuid 接到入站流程时，会静默得到强制输入而不是自动生成。入站函数现在直接调 uuid_gen 和 rand_password，用户无法自定义。

两个版本本身也不一致：第二版 ask_uuid 是 while 重输，第二版 ask_password 却是 die。UUID 正则 ^[0-9a-fA-F-]{36}$ 也太松，连字符放哪里都算通过。

修法：改名区分用途，并统一成循环重输。

```bash
ask_uuid_or_gen(){        # 入站用：空值自动生成
  local v
  while true; do
    read -r -p "UUID [默认随机生成]：" v
    [[ -z $v ]] && { uuid_gen; return; }
    [[ $v =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] && { echo "$v"; return; }
    warn "UUID 格式错误" >&2
  done
}
ask_uuid_required(){ # 中转出站用：同上但不允许空值 }
ask_password_or_gen(){ # 入站用：空值自动生成 }
ask_password_required(){ while true; do read -r -p "密码：" v; [[ -n $v ]] && { echo "$v"; return; }; warn "不能为空" >&2; done; }
```

然后把 1225、1260 行改为 ask_uuid_required，1275、1292、1306、1324 行改为 ask_password_required。删掉 ask_path，并把 add_vless_reality、add_trojan 等入站里的 uuid_gen/rand_password 改用 _or_gen 版本，才算真正实现"可自定义"。

## 二、生成的 sing-box JSON 是否合规（1.14）

| 协议 | 结论 | 说明 |
|---|---|---|
| VLESS + Reality 入站 | ✅ 基本正确 | tls.reality.handshake/private_key/short_id 写法没问题。flow 校验只允许 vision，ask_flow 形同虚设。 |
| VLESS WS+TLS 入站 | ✅ | 字段正确。 |
| VMess TCP 入站（692 行） | ❌ 会报错 | transport:{type:"tcp"} 不是合法的 V2Ray transport（可选值是 http/ws/quic/grpc/httpupgrade），裸 TCP 应直接不写 transport。sing-box check 会拒绝，这个功能必然失败。 |
| VMess 入站 alterId | ✅ | 入站用户里 alterId 是对的。出站字段是 alter_id（1264 行），也是对的，两处写法不同属正常。 |
| Trojan / Hysteria2 / TUIC / AnyTLS 入站 | ✅ | 字段合规。TUIC 的 alpn:["h3"]、zero_rtt_handshake 没问题。AnyTLS 版本正则 1\.(1[4-9]\|[2-9][0-9])\. 会把 2.x 误拒，应改用已有的 check_min_version 比较。 |
| Shadowsocks 入站 | ⚠️ | JSON 本身正确，但防火墙只放行 TCP（750 行），SS 的 UDP 转发不通。 |
| SOCKS / HTTP / Mixed 入站 | ✅ | users: [] 合法。安全问题见第四节。 |
| Naive 入站 | ✅ | 字段合规。链接 https://user:pass@… 的密码没有 URL 编码。 |
| ShadowTLS 入站 | ⚠️ 功能不完整 | v1/v2/v3 的字段写法没问题，但只生成 ShadowTLS 外壳，没有承载实际代理的内层入站和 detour，脚本自己也承认"信息不足以构成客户端配置"。建议与一个监听 127.0.0.1 的 Shadowsocks 入站成对生成，并用 detour 关联（请对照官方 ShadowTLS 文档确认）。 |
| Snell 入站 | ✅ | 官方文档确认：Snell 入站自 1.14.0 起提供，v5 使用 obfs_mode，v6 用 mode 取代它，并要求 psk 长度为 12 到 255 字节。脚本的字段和 psk 长度检查都对得上。 |
| WireGuard Endpoint（1017–1019、1006–1010 行） | ❌ 多处错误 | 见下。 |
| 配置骨架 | ⚠️ | "dns": {} 空对象合法，但中转出站的 server 用域名时需要配置域名解析。1.12 起 domain_resolver 与 route.default_domain_resolver 已是推荐写法，1.14 又移除了一批废弃特性，建议 route 加上 default_domain_resolver 并实测。 |

### WireGuard Endpoint 的具体错误

- **peer 字段写错。**官方结构里，对端地址用 peers.address 和 peers.port 两个独立字段表示。脚本写的是 endpoint:"host:port"，sing-box 严格解码会拒绝未知字段，check 必失败。服务端 peer 本来就不需要固定 endpoint（客户端会漫游），应改为可选，填了再拆成 address/port。
- **allowed_ips 填错对象（1006–1010 行）。**jq 里 --arg address "$address" 把服务端自己的接口地址当作 peer 的 allowed_ips。应使用循环里收集的 peer_ip，目前 peer_ip 只出现在文字说明里。
- **wg_ensure_iface 逻辑反了（980–985 行）。**system:true 时 sing-box 自己创建系统接口，官方说明是需要特权，且不能与已有系统接口冲突。脚本要求先手动建好 sbwg0，建好了反而冲突，没建则被 die，两条路都走不通。应删掉这个检查。
- **多 peer 信息丢失：**server_config/peer_config 只用了最后一个 peer 的变量，前面的 peer 在客户端信息里没有记录。

中转 WireGuard（1351–1358 行）同样用了 endpoint:$endpoint，并且硬编码 name:"sbwg0"，与服务端 WG 同名，同时存在时必冲突。中转用途建议 system:false，改用 address/port。

### 中转出站的字段问题

- **VLESS Reality 中转（1235 行）：**public_key:""、short_id:[""] 是占位符，没有向用户询问真实值，也缺少 Reality 客户端必需的 utls（utls:{enabled:true,fingerprint:"chrome"}）。这个模式必然 check 失败。要补问 public_key、short_id 并加 utls。
- **VLESS WS 中转：**路径写死 /ws，没有 Host 头，ask_path 虽然定义了却没用上。
- **Shadowsocks 中转：**2022 系列的密码必须是正确长度的 base64 密钥，但 ask_password 不校验。
- **链接生成：**rand_password 是 base64，Claude 模拟 1 万次，约 39% 含 /。这会直接破坏 trojan://、hysteria2://、anytls://、tuic:// 链接（/ 是 URI 分隔符）。建议改用 rand_hex 16，或在拼链接前做 percent-encode。SS 2022 的链接也应按 SIP002 写成百分号编码的明文 method:password，而不是整体 base64。

## 三、中转 / 落地逻辑

### 1. "指定入站中转"模式下新增入站走直连：是 bug，属设计缺陷

调用链是：add_inbound → relay_refresh_policy → relay_commit_policy "selective" …。relay_refresh_policy 从状态文件原样读回 selected_inbounds，这个列表不含新入站的 tag，所以新入站落到 final:"direct"。

"全部中转"模式不受影响，因为那条规则没有任何入站条件，会匹配所有流量。

另外，relay_refresh_policy 实际上白做了一次：备份、重写、重启服务（add_inbound 此前已重启过一次），结果和当前状态完全一致。

修法：让 add_inbound 把新 tag 传下去，并明确决定是否跟随中转。

```bash
# add_inbound 末尾
relay_on_new_inbound "$tag"

relay_on_new_inbound(){
  local tag="$1" mode
  [[ -f $RELAY_STATE_FILE ]] || return 0
  mode="$(jq -r '.mode // "direct"' "$RELAY_STATE_FILE")"
  [[ $mode == selective ]] || return 0          # all/direct 无需处理
  read -r -p "新入站 ${tag} 是否走当前中转？[Y/n]：" a
  [[ $a =~ ^[Nn]$ ]] && return 0
  local sel out
  sel="$(jq -c --arg t "$tag" '(.selected_inbounds + [$t]) | unique' "$RELAY_STATE_FILE")"
  out="$(jq -r '.outbound' "$RELAY_STATE_FILE")"
  relay_commit_policy selective "$out" "$sel"
}
```

此外，WireGuard 服务端 Endpoint 的 add_endpoint 没有走这个流程，选择性模式下它的流量同样默认直连，要一并处理。

### 2. 删除中转出站恢复直连：当前必然失败

relay_delete（1534–1553 行）先把出站从配置里删掉并 sing-box check，而此时 route.rules 还引用着这个已被删除的出站，check 会报"outbound not found"，于是提示"原配置未修改"。恢复直连的 relay_commit_policy "direct" 排在删除成功之后，永远走不到。也就是说，正在使用中的中转无法删除（这一点是逻辑推演，沙箱没有 sing-box，没有实际执行）。修法是在同一次 jq 里同时清理路由规则：

```bash
jq --arg tag "$name" '
  .outbounds |= map(select(.tag != $tag)) |
  .endpoints |= map(select(.tag != $tag)) |
  .route.rules |= map(select((.outbound // "") != $tag))
' "$CONFIG_FILE" > "$tmp"
```

check 通过并 mv 后，再把状态文件写成 direct，最后只重启一次（目前 relay_commit_policy 和 relay_delete 各重启一次）。

另外 relay_delete 同时从 endpoints 里删除，用户输入 wireguard-server 会把服务端 WG 一起删掉。应限制只能删除 direct 以外的出站和 relay-wg- 前缀的 endpoint。

### 3. 状态文件 relay-state.json

- 手写 JSON（1585 行）：用 echo 拼字符串，名称里含引号就会产生非法 JSON。中转名称（read -r name）完全没有校验，应限制为 ^[A-Za-z0-9._-]{1,32}$。应改用 jq -n 生成，并先写临时文件再 mv。
- direct 模式也写 active:true，语义混乱。切回直连时应删除状态文件，或写 active:false。
- 放在 /etc/sing-box/ 下有风险：官方 deb 包自带的 systemd 单元用的是目录模式（-C /etc/sing-box），会合并目录里所有 *.json。脚本现在用自己的单元（单文件 -c）所以暂时没事，但一旦用户恢复官方单元，relay-state.json 会被当配置加载并报错。建议移到 /var/lib/sing-box-manager/。
- selective 模式选择为空时等于全部中转：inbound:[] 的规则没有任何条件，匹配所有流量（逻辑推演）。必须校验至少选一个、且 tag 真实存在。
- 覆盖全部路由规则：.route.rules = (…) 会清空用户手工加的规则。建议只替换自己管理的规则（outbound 属于中转 tag 的），保留其他规则。
- all 模式的 jq 表达式（1566 行）：($selected | map(.) | if length == 0 then [] else . end) 没有意义，直接省略 inbound 键更清晰。
- 落地模式 relay_landing：没有确认就把路由重置为直连并重启服务，随后 cat 整个 client-info.txt（含所有密码，见下）。pause 还被调用了两次（函数内一次，菜单里一次）。

## 四、安全问题

- **无认证开放代理（高）：**SOCKS5/HTTP/Mixed 默认选项是"无认证"（第 789、812、835 行），且监听 0.0.0.0。公网上会被扫描并滥用。建议默认强制认证，或无认证时只监听 127.0.0.1，并二次确认。
- **服务端 WireGuard 私钥明文落盘（高）：**server_config 里的 PrivateKey = ${WG_PRIVATE_KEY}（1021 行）会写入 client-info.txt，与同一段文字里"服务端私钥：保存在服务器配置文件"自相矛盾。应从客户端信息里删掉；该段"服务端配置"本身也不是 sing-box 能用的格式，不应叫 wg-quick 配置。
- **敏感信息处理（中）：**所有密码/UUID 追加写入 client-info.txt（权限 600 是好的），但会无限增长，show_client_info 和 relay_landing 会整份 cat 到终端，备份还会再复制一份。建议备份只保留最近 N 份，并避免整份回显。
- **失败后无回滚，且丢失客户端信息（高，可用性）：**add_inbound 里 mv 之后才 restart_service，失败时配置已被替换，服务停止，所有用户断线，并且 save_client_info 还没执行，刚生成的密码永远看不到。应在重启失败时自动用刚做的备份恢复并重启，并且先保存客户端信息再重启。
- **端口冲突检查不完整（中）：**check_port_available 只看当前正在监听的端口，不看配置文件里已有的 listen_port。服务停止或重启失败期间，重复端口能通过检查，随后启动失败。应同时用 jq 检查现有入站和 endpoint 的端口。
- **防火墙（中）：**
  - ufw status | grep "Status: active" 依赖英文 locale。
  - UFW 未启用时会掉到 iptables 分支，iptables -I 的规则重启即丢，且仍然提示"成功"。
  - 只处理 IPv4。
  - 没有任何删除入站/关闭端口的功能。
- **服务以 root 运行，无加固（中）：**单元文件 User=root 且没有 CapabilityBoundingSet、ProtectSystem 等限制，也没有 WorkingDirectory。纯代理入站可以用低权限用户加 AmbientCapabilities=CAP_NET_BIND_SERVICE，WireGuard system 模式则需要 CAP_NET_ADMIN。
- **临时文件残留（低）：**mktemp "${CONFIG_DIR}/.config.XXXXXX" 在 set -e 退出或 Ctrl-C 时不会被清理（cleanup 只处理从未赋值的 TMP_DIR），留下包含完整配置的隐藏文件。应改成统一 TMP_DIR 并在 trap 中清理。
- **输入校验（低）：**用户名、域名、路径的校验总体不错，jq --arg 构造 JSON 也避免了注入，这是脚本的亮点。短板是中转名称/tag、ask_host 允许 999.999.999.999、证书不检查有效期和域名（openssl x509 -checkend、SAN），Reality 的握手目标也没有验证支持 TLS 1.3。证书续期后 sing-box 需要重启才会加载，也没有提示。
- **软件源安全（低）：**从 sing-box.app 下载 GPG 公钥后没有核对指纹。软件源写法与官方文档一致，这点没问题。

## 五、修改清单与最终结论

### 必须先修（P0 / P1，修完才能实测）

- 补 main：main(){ main_menu; }，并实现 add_protocol_menu（把 16 个 add_* 接起来，核对"17 项"的数量）。
- 修 die 语义：去掉全局 -e，改成 set -Euo pipefail，所有校验用 || return 1 显式处理，菜单循环里统一判断返回值。
- VMess TCP：删掉第 692 行的 transport:{type:"tcp"}。
- WireGuard Endpoint：peers 改用 address/port、allowed_ips 用 peer_ip、删掉 wg_ensure_iface、多 peer 全部写入客户端信息、从客户端信息中移除服务端私钥。
- 中转 WireGuard：同样改 address/port，用 system:false 或独立接口名。
- 中转 VLESS Reality：补问 public_key、short_id，加 utls。
- relay_delete：在同一次 jq 里同时清理 route.rules，并限制只能删中转。
- 选择性中转：新增入站时询问并追加到 selected_inbounds；校验选择不为空；状态文件改用 jq 生成并移出 /etc/sing-box/。
- add_inbound / add_endpoint 失败回滚，并先保存客户端信息再重启。
- 密码链接：rand_password 改 hex，或链接中做 percent-encode；SS 防火墙同时放行 UDP。
- ask_uuid / ask_password 改名并统一为循环重输（见第一节）。

### 建议随后修（P2）

无认证代理默认改为强制认证或仅监听 127.0.0.1；服务加固；备份保留份数；端口检查读取配置文件；VERSION 变量被 os-release 覆盖；public_ip 缓存；ask_mtu/keepalive 八进制问题；ShadowTLS 与内层 SS 成对生成；route.default_domain_resolver；去掉死代码。

### 验证建议

修完后，先在一台一次性测试机上逐个协议生成配置，并对每份配置单独运行 sing-box check -c，再做端到端连通测试，重点跑三类场景：全部中转、选择性中转后新增入站、删除在用中转。Claude 没有 sing-box 和 jq 环境，第三节里的路由推演和第二节里"必报错"的结论，仍需要在真机上确认。

Claude 表示：如需要，可以按上面清单给出修复后的完整脚本，或先出一份只含 P0/P1 的补丁。
