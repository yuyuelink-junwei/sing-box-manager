# sing-box-manager

sing-box 多协议交互式安装管理脚本（Debian / Ubuntu，x86_64 / arm64，sing-box 1.14+）。

- **15 种代理入站 + WireGuard Endpoint**：VLESS Reality、VLESS WS+TLS、VMess、VMess WS+TLS、Trojan、Shadowsocks、Hysteria2、TUIC、SOCKS、HTTP、Mixed、AnyTLS、Naive、ShadowTLS、Snell、WireGuard Endpoint
- **7 种中转出站**：VLESS、VMess、Trojan、Shadowsocks、Hysteria2、SOCKS、WireGuard
- **中转路由**：选择性 / 全部 / 直连三种策略，**落地节点模式**
- 备份与原子替换、`sing-box check` 校验、防火墙放行、systemd 服务管理、`client-info.txt` 客户端信息输出

## 快速开始

```bash
curl -fsSL https://raw.githubusercontent.com/yuyuelink-junwei/sing-box-manager/main/sing-box-manager.sh -o sing-box-manager.sh
chmod +x sing-box-manager.sh
sudo ./sing-box-manager.sh
```

`sing-box-manager.sh` 即最新稳定版 v7.1.0。需要 root 权限运行。

## 版本历史

| 版本 | 日期 | 行数 | 函数 | 入站 | 真机测试 | 结论 |
|---|---|---|---|---|---|---|
| v1 | 2026-12-07 | 1363 | 42 | 6 | 未测 | 首版 |
| v2.0.0 | 2026-12-07 | 2062 | 49 | 12 | 未测 | 协议翻倍 |
| v3.0.0 | 2026-12-07 | 1865 | 99 | 16 | 仅代码评审 | 不能上生产 |
| v4 | 2026-12-07 | 2268 | 112 | 16 | 14/16 端到端通过 | 不能上生产 |
| v5 | 2026-12-07 | 2028 | 93 | 16 | 12/16 端到端通过 | 不能上生产，比 v4 更差 |
| v6.0.0 | 2026-12-07 | 2554 | 115 | 16 | 16/16 端到端通过 | 不能上生产，最接近可用 |
| **v7.0.0** | 2026-12-07 | 2619 | 117 | 16 | **16/16 端到端通过** | **✅ 可以上生产** |
| **v7.0.1** | 2026-12-07 | 2622 | 117 | 16 | 显示修正，无功能改动 | **✅ 可以上生产** |
| **v7.1.0** | 2026-12-12 | 2798 | 123 | 16 | 二维码功能，假数据实测 | **✅ 可以上生产** |

### v1（首版，1363 行，42 个函数）

6 种入站：VLESS + Reality、VLESS + WebSocket + TLS、VMess、Trojan + TLS、Shadowsocks、Hysteria2。交互式菜单、配置备份、systemd 服务管理、防火墙放行、`client-info.txt` 客户端信息输出。

### v2.0.0（2062 行，49 个函数）

入站从 6 种扩到 **12 种**，新增 SOCKS、HTTP、Mixed、AnyTLS、TUIC、VMess + WebSocket + TLS。

### v3.0.0（1865 行，99 个函数）

入站从 12 种扩到 **16 种**，新增 WireGuard Endpoint、Naive、ShadowTLS、Snell；新增 **7 种中转出站**（VLESS / VMess / Trojan / Shadowsocks / Hysteria2 / SOCKS / WireGuard）与中转路由、落地节点模式。

Claude 代码评审结论：**不能上生产**，主菜单打不开；VMess transport 写法非法、WG Endpoint 写法有问题、relay_delete 路由引用有问题（后被真机测试证实）。

### v4（2268 行，112 个函数）

InstaBox 免费机真机测试：**14/16 入站端到端通过**，出口 IP 85.195.114.34；失败的是 Shadowsocks（network 写成字符串）和 WG Endpoint（peer address 写成数组 + 不存在的 endpoint 字段）。

发现 **12 个 bug**，主要问题：启动即崩（`PRETTY_NAME` 未定义）；安装报成功但服务没起（deb 默认配置占 8080 端口）；带密码的中转出站认证必败（密码带前导换行）；**全部中转 + 同机落地路由死循环**（25 秒 2 万次连接、CPU 300%）；在用中转删不掉；菜单 EOF 死循环；`relay_commit_policy` 会清空用户手工加的路由规则；中转状态文件仍是手写 echo JSON；`relay_delete` 只拦 direct，WireGuard 服务端会被误删。结论：**不能上生产**。评审记录见 `reports/my-review-v4.md`。

### v5（2028 行，93 个函数）

按 v4 的 12 个 bug 逐项修复。真机测试：**12/16 入站通过**，发现 **20 个 bug（6 个 P0、12 个 P1、2 个 P2）**，比 v4 更差。主要问题：安装永远失败（没配 sagernet APT 源）；BIN 路径错（`/usr/local/bin` vs deb 的 `/usr/bin`）；自带模板含 sing-box 1.13 已移除的 `dns` 出站致服务 crash-loop；VMess `users[].security` 非法字段；**中转路由静默失效**（10 请求 0 次中转）；`restart_service` 对 crash-loop 报成功；`die()` 只 return 不退出导致系统性"假成功"；中转删除 jq 运算符优先级错，什么都删不掉还谎报成功；`ask_*` 在 stdin EOF 时 busy 死循环。结论：**不能上生产**。

### v6.0.0（2554 行，115 个函数）

按 v5 测试报告修复：`set -Euo pipefail`、`die()` 改 exit 1、BIN 路径修正、sagernet 源、模板 DNS 修正、WG 两处修正等。真机测试：**16/16 入站部署成功、端到端 16/16 通过**，v5 的 20 个 bug 里 **19 个确认已修**；选择性中转 10 请求恰好 10 跳，全部中转 + 同机落地 10 请求恰好 10 跳、CPU 0.5%。

只剩 **3 个新 bug**：VLESS Reality 中转建不出来（`short_id` 写成数组，出站要求字符串，是 v5 到 v6 的回归）；WG 中转目标填 127.0.0.1 时握手不通但不报错；菜单里输错就整个程序退出。结论：**仍不能上生产，但已是三个版本里最接近可用的**。

### v7.0.0（2619 行，117 个函数）✅ 可以上生产

按 v6 测试报告 §11 的 3 条建议修复，只动了 22 行删、65 行增：

1. VLESS Reality 中转的 `short_id` 两处改回字符串（入站 Reality 仍是数组，正确）；
2. WG 中转目标为 127.0.0.1/localhost 时警告并建议改填本机主接口 IP（或自动解析成主接口 IP），无法取得主接口 IP 时取消创建、不静默写入；
3. 菜单导航层的输入错误改 `warn` + `return` 回菜单，不再 `die` 退出整个程序；部署/写入失败继续走 `die`。

真机回归测试：**16/16 入站部署成功、端到端 16/16 通过，中转创建 7/7**；v6 的 3 个 bug 全部确认已修（WG 中转经 127.0.0.1 为直接实测）；回归清单 100% 通过，**本次测试未发现任何新 bug**。

发布基线以本仓库的 `sing-box-manager-v7.sh` 为准，SHA-256：

```
859bdf3a8597007d19c6c799ada2cee711f190360a9e819132c6452ae5afb5e5
```

### v7.0.1（2622 行，117 个函数）✅ 可以上生产

v7.0.0 的补丁版，只改了 VLESS + Reality 节点信息显示：`add_vless_reality` 打印给用户的节点信息里补上三行——`Fingerprint：chrome`、`Type：tcp`、`Encryption：none`。vless:// 连接链接本身在 v7.0.0 里已经包含这三项，不用改；本次只动显示文字，无功能改动。diff 核对：相对 v7.0.0 仅版本号两处 + 新增三行，`bash -n` 通过。

SHA-256：

```
e87c5165cf0b1802fe6b144e16dd07ace53a4537a1f6e785490c025f69e15d37
```

### v7.1.0（2798 行，123 个函数）✅ 可以上生产

新增节点分享二维码：主菜单「5. 查看客户端配置」进入后先从 `client-info.txt` 解析分享链接（vless / vmess / trojan / ss / hysteria2 / anytls / tuic），去重后列出节点（协议 + host:port + 备注，vmess 解 base64 取 add/port/ps，不打印凭据），并直接给最新一条生成终端二维码；之后可输入编号生成其他节点的二维码，或输 `v` 用 less 查看客户端配置原文（不再先翻完整个文件）。

- 不强制新依赖：有 `qrencode` 就出码；没有时只提示手动安装命令并回退打印最新一条分享链接，查看流程里不装包，不影响查看功能。`qrencode` 不进默认依赖列表。
- vmess 标签解析优先用 `jq`，缺失时回退用 `python3`（`require_system` 强校验 python3）解析，不再显示「无法解析地址」。
- 终端二维码用 `qrencode -t ANSIUTF8 -m 2 -l L`；生成失败回退打印链接。
- PNG 需确认后才生成，写入 `/etc/sing-box/qrcodes/`（目录权限 700，文件权限 600，文件名带时间戳和链接哈希，不泄露凭据）。
- 编号输入用 `10#` 防 `08`/`09` 八进制报错。
- 注意：`client-info.txt` 是只追加的历史记录，已删除节点的旧链接仍可能出现在列表里，最新一条在列表中标有「← 最新」。
- 其余菜单和功能未改动。实测通过（去重、最新一条直接出码、编号选择含 09、PNG 生成与扫码内容一致、缺 qrencode 降级打印链接），`bash -n` 通过。

SHA-256：

```
0893bb7767ef3d9693d19784e2b067218270bb19f263f0fa8550fe47b3679b2d
```

## 真机测试报告

每版 v4–v7 都在 InstaBox 免费机（Debian 13）上实测，测完彻底清理（端口回基线、NetCommand Pro 与团队主页均 200、无残留），报告在 `reports/`：

- `reports/v4-test-report.md` — v4 真机测试：14/16，12 个 bug
- `reports/v5-test-report.md` — v5 真机测试：12/16，20 个 bug
- `reports/v6-test-report.md` — v6 真机测试：16/16，3 个新 bug
- `reports/v7-test-report.md` — v7 真机回归：16/16，0 新 bug，可上生产
- `reports/claude-review-v3.md` — Claude 对 v3 的代码评审
- `reports/my-review-v4.md` — Muse 对 v4 测试报告的逐行复核

测试口径：安装 → 16 入站逐个部署 + 端到端（含 WG 经 eth0 IP；ShadowTLS 仅握手，设计如此）→ 7 中转创建 → 全部/选择性/直连三场景各跑 10 请求并数中转跳数（不只看 200）→ 在用/未用/WG 中转删除 → EOF 与无效输入 → 连续重启 NRestarts 不变 → 卸载清理验证。

## 流程说明

脚本由 ChatGPT 起草，Muse 接管审核（逐项在脚本原文里 grep 核对修复是否落地），每版都在真机上实测、测完清理，报告驱动下一版。v1–v3 未做真机测试；v4 起每版均有真机测试报告。
