# node-manager 节点管理脚本

一台机器同时部署 **HY2 / TUIC / VMess / VLESS** 四种节点协议的菜单式管理脚本，面向 Oracle 免费机等小内存 VPS（1GB 内存可跑）。安装、删除、换域名、查看链接、重启、更新证书都在菜单里完成，不用记命令。

## 协议一览

| 协议 | 内核 | 传输 | 说明 |
| --- | --- | --- | --- |
| HY2（Hysteria2） | hysteria 官方程序 | UDP + 端口跳跃（3 个连续端口） | 抗丢包，速度快 |
| TUIC | sing-box | UDP（QUIC，ALPN h3） | 低延迟 |
| VMess | sing-box | TCP 裸连（AEAD 加密） | 兼容性最好 |
| VLESS-Reality | sing-box | TCP，xtls-rprx-vision，借 www.microsoft.com 伪装握手 | 抗封锁能力强 |

TUIC / VMess / VLESS 共用同一个 sing-box 内核，HY2 用独立的 hysteria 程序，互不影响，删一个不影响其他。

## 环境要求

- Debian / Ubuntu 系统（用 apt 装内核和工具），带 systemd
- root 权限运行
- 一个域名，A 记录指向服务器公网 IP（链接和证书用这个域名）
- 云厂商安全列表 / 防火墙放行节点端口（见下文「防火墙」）
- 内存 1GB 即可；架构 amd64 / arm64 均可

## 快速开始

### 一条命令下载并运行

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/wck166/node-manager/main/node-manager.sh)
```

脚本会自动把自己存到 `/root/node-manager.sh` 并创建 `ht` 快捷方式，以后在终端输入 `ht` 就能调出菜单。

也可以手动下载后运行，或把脚本文件直接拷贝到服务器的 `/root/` 目录：

```bash
curl -fsSL -o /root/node-manager.sh https://raw.githubusercontent.com/wck166/node-manager/main/node-manager.sh
chmod +x /root/node-manager.sh
bash /root/node-manager.sh
```

- 首次运行会先问域名：输入你自己的域名（A 记录须已指向本机 IP），直接回车用默认值。
- 脚本会自动创建 `ht` 快捷方式，以后在终端输入 `ht` 就能调出菜单。
- 缺失的工具（curl / openssl / jq 等）会自动 apt 安装。

### 3. 安装节点

主菜单选 `1`（安装节点），再选：

```
1) HY2
2) TUIC
3) VMess
4) VLESS
5) 全部安装
0) 返回
```

选 `5` 一次装齐四个。安装时脚本自动完成：

- 装内核（hysteria / sing-box 官方安装方式）
- **先检测端口冲突再建端口**：随机端口在 20000–60000 之间选，选之前查正在监听的 socket 和已有节点配置预留的端口，占用就换一个；HY2 的端口跳跃段（3 个连续端口）整段逐个检测，全空闲才用
- 随机生成密码 / UUID / Reality 密钥对
- 签发自签证书（ECDSA P-256 带 SAN，**有效期 10 年**）
- 放行本机防火墙对应端口（iptables 已全放行的机器自动跳过）
- 启动服务并打印分享链接

### 4. 导入客户端

主菜单选 `4`（查看节点信息与链接），复制链接导入客户端：

- **v2rayN**：HY2 节点需要把内核类型设为 sing-box
- **Karing**：四个协议都支持，链接直接导入
- 节点名明文显示在链接末尾（`#` 后面），导入后一目了然

## 主菜单说明

```
1) 安装节点        单装或全部安装；已有配置重装会保留原端口/密码/UUID，只修复重启
2) 删除节点        单删、删除全部节点（保留内核），或全部清除（连内核和脚本一起删）
3) 换域名          重新签证书、更新 TUIC 的 SNI 并重启；换完记得改域名 A 记录
4) 查看节点信息与链接  域名、证书到期时间、各节点状态和分享链接
5) 重启服务        重启 hysteria 和 sing-box
6) 更新证书        重新签 10 年证书并重启，链接不变
0) 退出
```

## 防火墙

脚本只处理**机器自身**的 iptables（自动放行节点端口）。**云厂商的安全列表 / 安全组**脚本管不了，必须自己在控制台放行：

- HY2：UDP，跳跃段 3 个端口（如 35841-35843）
- TUIC：UDP，单端口
- VMess / VLESS：TCP，各单端口

端口是随机生成的，装完在菜单 `4` 里看实际端口。图省事可以入站全放行（Oracle 免费机常见做法）；想精细控制就按实际端口逐个放行。Oracle 机器注意：控制台安全列表和机器 iptables 是两道锁，都要开。

## 证书说明

- HY2 / TUIC 用自签 ECDSA 证书（带 SAN），有效期 10 年，链接里带 `insecure=1` 等跳过验证参数，客户端导入直接可用
- VMess 裸 TCP 不需要证书（VMess 本身 AEAD 加密）
- VLESS-Reality 不需要证书（借 www.microsoft.com 做握手伪装）
- 证书快到期或换了域名时，菜单 `6` 更新证书，链接不变

## 节点名

节点名按机器 hostname 区分，方便多台机器时在客户端里分辨；名字里的国旗按本机公网 IP 所在国家自动确定（下面以日本为例）：

- hostname 含 `ARM` 或 `arm`：`🌍🇯🇵 oracle_ARM_hy2` 等
- hostname 含 `ubuntu`：`🇯🇵🌍 oracle ubuntu_hy2` 等
- hostname 含 `debian`：`🌍🇯🇵 oracle_Debian_hy2` 等
- 其他 hostname：`🇯🇵🌍🇯🇵 oracle-hy2` 等

想改名字直接编辑脚本开头的 `HY2_NAME` / `TUIC_NAME` / `VMESS_NAME` / `VLESS_NAME`。

## 常见问题

**装完连不上？**
先查防火墙：云安全列表和机器 iptables 都放行了没有。再查域名 A 记录是不是指向本机当前公网 IP（临时公网 IP 的机器重启后 IP 会变，域名要跟着改）。

**Karing 里 HY2 报 invalid argument？**
删掉该节点配置里的端口跳跃（server_ports / mport），只留主端口单端口即可，主端口本来就通。

**Karing 报 invalid public_key / 节点数据异常？**
Karing 会按节点名缓存旧数据。导入过错误链接后，删节点并**换个节点名**重新导入。

**重装会换端口密码吗？**
不会。检测到已有配置时保留原端口、密码、UUID，只重写配置并重启。想换一套新的，先菜单 `2` 删除该节点，再重新安装。

**删除节点会卸内核吗？**
单删和「删除全部节点」不会，只删服务、配置、证书，内核保留。想连内核一起卸，用删除菜单里的「全部清除」：节点、内核、配置、证书、脚本、ht 快捷方式全部删掉，回到没装过的状态（执行前要输入 yes 确认）。

**VMess 为什么不用 WS / TLS？**
自签证书套 TLS 会被新版客户端拒绝，明文 WS 握手会被路径中间设备识别掐断。VMess 裸 TCP 本身加密、无明文握手特征，实测最稳。

**VLESS 为什么不用 443 端口？**
443 常被面板 / 网站占用。Reality 不挑端口，脚本用随机高位端口，避免冲突。

## 文件位置

| 内容 | 路径 |
| --- | --- |
| 脚本 | `/root/node-manager.sh`（快捷方式 `ht`） |
| 域名记录 | `/root/.node-manager-domain` |
| HY2 配置 / 证书 | `/etc/hysteria/` |
| sing-box 配置 | `/etc/sing-box/config.json`（由入站片段拼成） |
| sing-box 入站片段 | `/etc/sing-box/inbounds.d/`（tuic.json / vmess.json / vless.json） |
| VLESS 公钥 | `/etc/sing-box/vless-public-key`（生成链接用，私钥在 vless.json 里） |

## 安全提醒

- 分享链接里包含密码 / UUID / 公钥，不要发给不信任的人
- 脚本以 root 运行，安装内核时从官方源下载（get.hy2.sh / sing-box.app）
- 节点仅供个人学习与自用，请遵守当地法律法规和云厂商服务条款

## 致谢

VLESS-Reality + HY2 双协议思路参考安迪跨境的 Oracle 节点教程：https://andykj.com/oracle-node-guide/
