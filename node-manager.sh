#!/bin/bash
# 节点管理脚本：HY2 / TUIC / VMess / VLESS
# 菜单：安装 / 删除节点 / 换域名 / 查看信息 / 重启服务 / 更新证书 / 全部清除 / 退出
# 删除单个节点只删服务、配置、证书；全部清除连内核和脚本一起删，确认后只输出一行完成提示。
# 用法：root 运行 bash /root/node-manager.sh 或 ./node-manager.sh，或直接输入 ht（已设快捷方式）
set -u

DOMAIN_FILE="/root/.node-manager-domain"
HY2_DIR="/etc/hysteria"
SB_DIR="/etc/sing-box"
SB_FRAG_DIR="/etc/sing-box/inbounds.d"
DEFAULT_DOMAIN="node.example.com"

# 节点名里的国旗按本机公网 IP 所在国家确定，不固定写死
# 查询失败时用上次缓存的国家，再没有就默认 JP
country_flag() {
  local cc="" cache="/root/.node-manager-country"
  cc=$(curl -s --max-time 3 https://api.country.is 2>/dev/null | sed -n 's/.*"country":"\([A-Z][A-Z]\)".*/\1/p')
  [ -z "$cc" ] && cc=$(curl -s --max-time 3 https://ipapi.co/country/ 2>/dev/null | tr -dc 'A-Z' | cut -c1-2)
  if [ ${#cc} -eq 2 ]; then echo "$cc" > "$cache" 2>/dev/null
  elif [ -f "$cache" ]; then cc=$(cat "$cache")
  else cc="JP"; fi
  local ch cp
  for ch in $(echo "$cc" | cut -c1) $(echo "$cc" | cut -c2); do
    cp=$((0x1F1E6 + $(printf '%d' "'$ch") - 65))
    local fmt
    fmt=$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' 240 $((128 + ((cp >> 12) & 63))) $((128 + ((cp >> 6) & 63))) $((128 + (cp & 63))))
    printf "$fmt"
  done
}
FLAG=$(country_flag)

# 节点名直接用明文输出（不做 URL 编码），按机器（hostname）区分名称，国旗按 IP 国家
case "$(hostname)" in
  *ARM*|*arm*)
    # ARM 新机 hostname 是 oracle-ARM001，按 ARM 标注节点名，与 Ubuntu/Debian 两套区分，
    # 避免重名导致 Karing 按名缓存冲突
    HY2_NAME="🌍${FLAG} oracle_ARM_hy2"
    TUIC_NAME="🌍${FLAG} oracle_ARM_tuic"
    VMESS_NAME="🌍${FLAG} oracle_ARM_Vmess"
    VLESS_NAME="🌍${FLAG} oracle_ARM_vless"
    ;;
  *ubuntu*|*Ubuntu*)
    HY2_NAME="${FLAG}🌍 oracle ubuntu_hy2"
    TUIC_NAME="${FLAG}🌍 oracle ubuntu_tuic"
    VMESS_NAME="${FLAG}🌍 oracle ubuntu_Vmess"
    VLESS_NAME="${FLAG}🌍 oracle ubuntu_vless"
    ;;
  *Debian*|*debian*)
    HY2_NAME="🌍${FLAG} oracle_Debian_hy2"
    TUIC_NAME="🌍${FLAG} oracle_Debian_tuic"
    VMESS_NAME="🌍${FLAG} oracle_Debian_Vmess"
    VLESS_NAME="🌍${FLAG} oracle_Debian_vless"
    ;;
  *)
    HY2_NAME="${FLAG}🌍${FLAG} oracle-hy2"
    TUIC_NAME="${FLAG}🌍${FLAG} oracle-tuic"
    VMESS_NAME="${FLAG}🌍${FLAG} oracle-vmess"
    VLESS_NAME="${FLAG}🌍${FLAG} oracle-vless"
    ;;
esac

DOMAIN="$DEFAULT_DOMAIN"
[ -f "$DOMAIN_FILE" ] && DOMAIN="$(cat "$DOMAIN_FILE")"

need_root() {
  if [ "$(id -u)" -ne 0 ]; then echo "请用 root 运行本脚本"; exit 1; fi
}

# 本机 DNS 自检修复：部分云镜像（如 Oracle Ubuntu Minimal）systemd-resolved 未启用，
# 但 /etc/resolv.conf 指向它的 stub 127.0.0.53，sing-box 解析目标域名全部失败，
# 表现为四节点装完服务都在运行、客户端却全不通。装节点前先修好，解析正常则静默跳过。
ensure_dns() {
  getent hosts www.microsoft.com >/dev/null 2>&1 && getent hosts www.google.com >/dev/null 2>&1 && return 0
  if grep -q '127\.0\.0\.53' /etc/resolv.conf 2>/dev/null && command -v systemctl >/dev/null 2>&1; then
    echo "本机 DNS 解析异常（systemd-resolved 未运行），正在启用..."
    systemctl enable --now systemd-resolved >/dev/null 2>&1 || true
    sleep 1
    # 旧进程未注册 D-Bus 时 resolvectl 会超时，重启一次再测
    if ! getent hosts www.microsoft.com >/dev/null 2>&1; then
      systemctl restart systemd-resolved >/dev/null 2>&1 || true
      sleep 1
    fi
  fi
  if getent hosts www.microsoft.com >/dev/null 2>&1 && getent hosts www.google.com >/dev/null 2>&1; then
    echo "DNS 解析已恢复"
    return 0
  fi
  echo "警告：本机 DNS 解析仍异常，节点装完可能连不上，请先检查 /etc/resolv.conf 与 systemd-resolved 状态"
  return 0
}

ensure_tools() {
  local missing=0
  for t in curl openssl jq ss; do command -v "$t" >/dev/null 2>&1 || missing=1; done
  command -v sudo >/dev/null 2>&1 || missing=1
  if [ "$missing" = 1 ]; then
    echo "正在安装缺失的工具（curl/openssl/jq/iproute2/sudo）..."
    apt-get update -qq && apt-get install -y -qq curl openssl jq iproute2 sudo || { echo "工具安装失败"; exit 1; }
  fi
}

# 端口是否已被占用：查正在监听的 socket + 已有节点配置里预留的端口（服务没启动时 ss 查不到）
port_in_use() {
  local p="$1" f v
  ss -tlnp 2>/dev/null | grep -q ":$p " && return 0
  ss -ulnp 2>/dev/null | grep -q ":$p " && return 0
  if [ -f "$HY2_DIR/config.yaml" ]; then
    local hs he
    hs=$(grep -E '^listen:' "$HY2_DIR/config.yaml" | grep -oE '[0-9]+' | head -1)
    he=$(grep -E '^listen:' "$HY2_DIR/config.yaml" | grep -oE '[0-9]+' | tail -1)
    if [ -n "$hs" ] && [ "$p" -ge "$hs" ] && [ "$p" -le "$he" ]; then return 0; fi
  fi
  for f in "$SB_FRAG_DIR"/*.json; do
    [ -f "$f" ] || continue
    v=$(jq -r '.listen_port // empty' "$f" 2>/dev/null)
    [ "$v" = "$p" ] && return 0
  done
  return 1
}

# 随机取一个空闲端口（先检测没被占用，再用）
rand_port() {
  local p
  for _ in $(seq 1 50); do
    p=$(shuf -i 20000-60000 -n 1)
    port_in_use "$p" || { echo "$p"; return 0; }
  done
  echo "随机端口多次冲突，请稍后再试" >&2
  return 1
}


# 放行防火墙端口（新机器 iptables 默认 REJECT 时节点装完也连不上）：只加本节点端口的规则，已全放行则跳过
open_firewall_port() {
  local proto="$1" ports="$2"
  command -v iptables >/dev/null 2>&1 || return 0
  # INPUT 已全放行（policy ACCEPT 且有全放行规则）就不用加
  if iptables -L INPUT -n 2>/dev/null | grep -q "ACCEPT.*all.*0.0.0.0/0.*0.0.0.0/0"; then return 0; fi
  if ! iptables -C INPUT -p "$proto" --dport "$ports" -j ACCEPT 2>/dev/null; then
    iptables -I INPUT -p "$proto" --dport "$ports" -j ACCEPT 2>/dev/null && echo "已放行防火墙 $proto $ports"
    # 有持久化文件就保存，重启不丢
    [ -f /etc/iptables/rules.v4 ] && iptables-save > /etc/iptables/rules.v4 2>/dev/null
  fi
}

# 按当前域名签发自签证书（10 年，参考 andykj.com/oracle-node-guide）
gen_cert() {
  mkdir -p "$HY2_DIR"
  # ECDSA P-256：证书比 RSA 2048 小一半以上，握手包更小，过小 MTU 链路更容易（2026-12-12 由 RSA 改为 ECDSA，原因见 TUIC 握手大包丢失）
  # 必须带 SAN：只有 CN 的证书会被新版客户端拒绝（x509: certificate relies on legacy Common Name field, use SANs instead），VMess 在 v2rayN/Karing 连不上就是这个原因
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -keyout "$HY2_DIR/key.pem" -out "$HY2_DIR/cert.pem" -days 3650 -nodes -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" 2>/dev/null || { echo "证书签发失败"; return 1; }
  id hysteria >/dev/null 2>&1 && chown hysteria:hysteria "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
  chmod 640 "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
}

# 把证书同步到 sing-box 目录；没有证书就先签一张（TUIC 单独安装时也会自动签发）
sync_cert_to_singbox() {
  [ -f "$HY2_DIR/cert.pem" ] || gen_cert || return 1
  mkdir -p "$SB_DIR"
  cp "$HY2_DIR/cert.pem" "$SB_DIR/cert.pem"
  cp "$HY2_DIR/key.pem" "$SB_DIR/key.pem"
  id sing-box >/dev/null 2>&1 && chown sing-box:sing-box "$SB_DIR/cert.pem" "$SB_DIR/key.pem"
  chmod 640 "$SB_DIR/cert.pem" "$SB_DIR/key.pem"
}

hy2_link() {
  local port pass
  [ -f "$HY2_DIR/config.yaml" ] || return 1
  port=$(grep -E '^listen:' "$HY2_DIR/config.yaml" | sed -E 's/.*:([0-9]+).*/\1/')
  pass=$(grep -E '^\s+password:' "$HY2_DIR/config.yaml" | awk '{print $2}' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
  [ -n "$port" ] && [ -n "$pass" ] || return 1
  echo "hysteria2://$pass@$DOMAIN:$port/?sni=$DOMAIN&insecure=1#$HY2_NAME"
}

tuic_link() {
  local port uuid pass
  if [ -f "$SB_FRAG_DIR/tuic.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
    pass=$(jq -r '.users[0].password' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
  else
    # 兼容未拆分成片段的整份配置
    port=$(jq -r '.inbounds[]? | select(.type=="tuic") | .listen_port' "$SB_DIR/config.json" 2>/dev/null)
    uuid=$(jq -r '.inbounds[]? | select(.type=="tuic") | .users[0].uuid' "$SB_DIR/config.json" 2>/dev/null)
    pass=$(jq -r '.inbounds[]? | select(.type=="tuic") | .users[0].password' "$SB_DIR/config.json" 2>/dev/null)
  fi
  [ -n "$port" ] && [ "$port" != "null" ] && [ -n "$uuid" ] && [ "$uuid" != "null" ] || return 1
  echo "tuic://$uuid:$pass@$DOMAIN:$port?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=$DOMAIN&insecure=1&allowInsecure=1&allow_insecure=1#$TUIC_NAME"
}

vmess_link() {
  local port uuid
  if [ -f "$SB_FRAG_DIR/vmess.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/vmess.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/vmess.json" 2>/dev/null)
  else
    # 兼容未拆分成片段的整份配置
    port=$(jq -r '.inbounds[]? | select(.type=="vmess") | .listen_port' "$SB_DIR/config.json" 2>/dev/null)
    uuid=$(jq -r '.inbounds[]? | select(.type=="vmess") | .users[0].uuid' "$SB_DIR/config.json" 2>/dev/null)
  fi
  [ -n "$port" ] && [ "$port" != "null" ] && [ -n "$uuid" ] && [ "$uuid" != "null" ] || return 1
  # 用 URI 格式（vmess://uuid@host:port?...#名字），节点名明文显示，和 HY2/TUIC 链接一致；
  # 旧的 base64 JSON 格式名字藏在编码里看不见。v2rayN / Karing 均可导入 URI 格式。
  echo "vmess://${uuid}@${DOMAIN}:${port}?encryption=auto&type=tcp#${VMESS_NAME}"
}

vless_link() {
  local port uuid sid pubk
  if [ -f "$SB_FRAG_DIR/vless.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    sid=$(jq -r '.tls.reality.short_id[0]' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
  else
    # 兼容未拆分成片段的整份配置
    port=$(jq -r '.inbounds[]? | select(.type=="vless") | .listen_port' "$SB_DIR/config.json" 2>/dev/null)
    uuid=$(jq -r '.inbounds[]? | select(.type=="vless") | .users[0].uuid' "$SB_DIR/config.json" 2>/dev/null)
    sid=$(jq -r '.inbounds[]? | select(.type=="vless") | .tls.reality.short_id[0]' "$SB_DIR/config.json" 2>/dev/null)
  fi
  # 公钥不在 sing-box 配置里（配置只有私钥），安装时单独存文件，生成链接时读出来
  pubk=$(cat "$SB_DIR/vless-public-key" 2>/dev/null)
  [ -n "$port" ] && [ "$port" != "null" ] && [ -n "$uuid" ] && [ "$uuid" != "null" ] && [ -n "$pubk" ] || return 1
  # VLESS-Reality 链接，节点名明文显示；sni/fp 是 Reality 伪装参数（借 www.microsoft.com 握手）
  echo "vless://${uuid}@${DOMAIN}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=${pubk}&sid=${sid}&type=tcp#${VLESS_NAME}"
}

# 把旧的整份 /etc/sing-box/config.json 拆成入站片段（首次使用脚本时迁移）
migrate_singbox_fragments() {
  [ -f "$SB_DIR/config.json" ] || return 0
  mkdir -p "$SB_FRAG_DIR"
  local t
  for t in tuic vmess vless; do
    if [ ! -f "$SB_FRAG_DIR/$t.json" ] && jq -e ".inbounds[]? | select(.type==\"$t\")" "$SB_DIR/config.json" >/dev/null 2>&1; then
      jq ".inbounds[]? | select(.type==\"$t\")" "$SB_DIR/config.json" > "$SB_FRAG_DIR/$t.json"
    fi
  done
}

# 用入站片段拼出 /etc/sing-box/config.json 并校验
rebuild_singbox_config() {
  local frags
  frags=$(ls "$SB_FRAG_DIR"/*.json 2>/dev/null)
  [ -n "$frags" ] || { echo "没有 sing-box 入站，跳过拼配置"; return 1; }
  # 先拼到临时文件并校验，通过了才覆盖正式配置，避免坏配置在重启时拖垮已有节点
  # shellcheck disable=SC2086
  jq -s '{log:{level:"warn",timestamp:true}, inbounds: ., outbounds:[{type:"direct",tag:"direct"}], route:{final:"direct"}}' $frags > "$SB_DIR/config.json.tmp" || return 1
  sing-box check -c "$SB_DIR/config.json.tmp" || { rm -f "$SB_DIR/config.json.tmp"; return 1; }
  mv "$SB_DIR/config.json.tmp" "$SB_DIR/config.json"
}

install_hy2() {
  echo "--- 安装 HY2 ---"
  if ! command -v hysteria >/dev/null 2>&1; then
    echo "正在安装 Hysteria2 内核..."
    bash <(curl -fsSL https://get.hy2.sh/) || { echo "Hysteria2 安装失败"; return 1; }
  fi
  local port pass
  port=""; pass=""
  if [ -f "$HY2_DIR/config.yaml" ]; then
    port=$(grep -E '^listen:' "$HY2_DIR/config.yaml" | sed -E 's/.*:([0-9]+).*/\1/')
    pass=$(grep -E '^\s+password:' "$HY2_DIR/config.yaml" | awk '{print $2}' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
    echo "检测到已有 HY2 配置，保留原端口和密码。"
  fi
  if [ -z "$port" ] || [ -z "$pass" ]; then
    port=$(rand_port) || return 1
    # 密码用 URL 安全的 base64（+ / = 会破坏分享链接的解析）
    pass=$(openssl rand -base64 24 | tr '+/' '-_' | tr -d '=')
    echo "固定端口：$port（随机生成）"
  fi
  [ -f "$HY2_DIR/cert.pem" ] || gen_cert || return 1
  cat > "$HY2_DIR/config.yaml" <<EOF
listen: :$port
auth:
  type: password
  password: $pass
tls:
  cert: $HY2_DIR/cert.pem
  key: $HY2_DIR/key.pem
masquerade:
  type: proxy
  proxy:
    url: https://www.bing.com
    rewriteHost: true
EOF
  id hysteria >/dev/null 2>&1 && chown hysteria:hysteria "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
  chmod 640 "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
  # enable --now 对已运行的服务不会重启，必须用 restart 才能让新配置生效
  open_firewall_port udp "$port"
  systemctl enable hysteria-server
  systemctl restart hysteria-server
  sleep 1
  if systemctl is-active --quiet hysteria-server; then
    echo "HY2 已启动"
    echo "HY2 链接：$(hy2_link)"
  else
    echo "HY2 启动失败："; journalctl -u hysteria-server --no-pager | tail -20
    return 1
  fi
}

install_tuic() {
  echo "--- 安装 TUIC ---"
  if ! command -v sing-box >/dev/null 2>&1; then
    echo "正在安装 sing-box 内核..."
    bash <(curl -fsSL https://sing-box.app/deb-install.sh) || { echo "sing-box 安装失败"; return 1; }
  fi
  mkdir -p "$SB_FRAG_DIR"
  migrate_singbox_fragments
  local port uuid pass
  port=""; uuid=""; pass=""
  if [ -f "$SB_FRAG_DIR/tuic.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
    pass=$(jq -r '.users[0].password' "$SB_FRAG_DIR/tuic.json" 2>/dev/null)
    [ "$port" = "null" ] && port=""
    [ "$uuid" = "null" ] && uuid=""
    [ "$pass" = "null" ] && pass=""
    [ -n "$port" ] && echo "检测到已有 TUIC 配置，保留原端口和账号。"
  fi
  [ -n "$port" ] || { port=$(rand_port) || return 1; echo "TUIC 端口：$port（随机生成，UDP）"; }
  [ -n "$uuid" ] || uuid=$(cat /proc/sys/kernel/random/uuid)
  # 密码用 URL 安全的 base64（+ / = 会破坏分享链接的解析，v2rayN 会报 parse uri failed）
  [ -n "$pass" ] || pass=$(openssl rand -base64 16 | tr '+/' '-_' | tr -d '=')
  sync_cert_to_singbox || return 1
  cat > "$SB_FRAG_DIR/tuic.json" <<EOF
{
  "type": "tuic",
  "tag": "tuic-in",
  "listen": "::",
  "listen_port": $port,
  "users": [
    {
      "uuid": "$uuid",
      "password": "$pass"
    }
  ],
  "congestion_control": "bbr",
  "tls": {
    "enabled": true,
    "server_name": "$DOMAIN",
    "alpn": ["h3"],
    "certificate_path": "$SB_DIR/cert.pem",
    "key_path": "$SB_DIR/key.pem"
  }
}
EOF
  rebuild_singbox_config || return 1
  open_firewall_port udp "$port"
  # enable --now 对已运行的服务不会重启，必须用 restart 才能让新配置生效
  systemctl enable sing-box
  systemctl restart sing-box
  sleep 1
  if systemctl is-active --quiet sing-box; then
    echo "TUIC 已启动"
    echo "TUIC 链接：$(tuic_link)"
    echo "提示：链接里同时带了 insecure=1、allowInsecure=1、allow_insecure=1 三种跳过证书验证的参数（对照 argosbx），sing-box、mihomo/Karing、v2rayN 各认其中一种，都能用。"
  else
    echo "TUIC 启动失败："; journalctl -u sing-box --no-pager | tail -20
    return 1
  fi
}

# VMess 与 TUIC 共用同一个 sing-box 内核（sing-box 的第二个入站协议）
install_vmess() {
  echo "--- 安装 VMess ---"
  if ! command -v sing-box >/dev/null 2>&1; then
    echo "正在安装 sing-box 内核..."
    bash <(curl -fsSL https://sing-box.app/deb-install.sh) || { echo "sing-box 安装失败"; return 1; }
  fi
  mkdir -p "$SB_FRAG_DIR"
  migrate_singbox_fragments
  local port uuid
  port=""; uuid=""
  if [ -f "$SB_FRAG_DIR/vmess.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/vmess.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/vmess.json" 2>/dev/null)
    [ "$port" = "null" ] && port=""
    [ "$uuid" = "null" ] && uuid=""
    [ -n "$port" ] && echo "检测到已有 VMess 配置，保留原端口和账号。"
  fi
  [ -n "$port" ] || { port=$(rand_port) || return 1; echo "VMess 端口：$port（随机生成，TCP）"; }
  [ -n "$uuid" ] || uuid=$(cat /proc/sys/kernel/random/uuid)
  # VMess 裸 TCP（不用 WS、不用 TLS）：WS+TLS 自签证书被新版客户端拒绝（无 SAN 报 legacy CN、
  # 带 SAN 报 unknown authority，新版 Xray 不认 allowInsecure，Karing 开 insecure 也不通）；
  # 明文 WS 的 HTTP 升级握手会被路径中间设备识别并注入 RST 掐断（2026-12-12 Debian 抓包证实：
  # 服务器回 101 后 1-3ms 出现伪造 RST）。VMess 本身 AEAD 加密，裸 TCP 无明文握手特征。
  cat > "$SB_FRAG_DIR/vmess.json" <<EOF
{
  "type": "vmess",
  "tag": "vmess-in",
  "listen": "::",
  "listen_port": $port,
  "users": [
    {
      "uuid": "$uuid",
      "alterId": 0
    }
  ]
}
EOF
  rebuild_singbox_config || return 1
  open_firewall_port tcp "$port"
  # enable --now 对已运行的服务不会重启，必须用 restart 才能让新配置生效
  systemctl enable sing-box
  systemctl restart sing-box
  sleep 1
  if systemctl is-active --quiet sing-box; then
    echo "VMess 已启动"
    echo "VMess 链接：$(vmess_link)"
    echo "提示：VMess 裸 TCP（本身加密内容），v2rayN / Karing 导入链接直接可用。"
  else
    echo "VMess 启动失败："; journalctl -u sing-box --no-pager | tail -20
    return 1
  fi
}

# VLESS-Reality 与 TUIC/VMess 共用 sing-box 内核（参考 andykj.com/oracle-node-guide 的 VLESS+HY2 方法）
install_vless() {
  echo "--- 安装 VLESS ---"
  if ! command -v sing-box >/dev/null 2>&1; then
    echo "正在安装 sing-box 内核..."
    bash <(curl -fsSL https://sing-box.app/deb-install.sh) || { echo "sing-box 安装失败"; return 1; }
  fi
  mkdir -p "$SB_FRAG_DIR"
  migrate_singbox_fragments
  local port uuid privk pubk sid keypair
  port=""; uuid=""; privk=""; pubk=""; sid=""
  if [ -f "$SB_FRAG_DIR/vless.json" ]; then
    port=$(jq -r '.listen_port' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    uuid=$(jq -r '.users[0].uuid' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    privk=$(jq -r '.tls.reality.private_key' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    sid=$(jq -r '.tls.reality.short_id[0]' "$SB_FRAG_DIR/vless.json" 2>/dev/null)
    pubk=$(cat "$SB_DIR/vless-public-key" 2>/dev/null)
    [ "$port" = "null" ] && port=""
    [ "$uuid" = "null" ] && uuid=""
    [ "$privk" = "null" ] && privk=""
    [ "$sid" = "null" ] && sid=""
    [ -n "$port" ] && echo "检测到已有 VLESS 配置，保留原端口和账号。"
  fi
  # 443 被 nginx 面板占用，VLESS 用随机高位 TCP 端口（Reality 不挑端口）
  [ -n "$port" ] || { port=$(rand_port) || return 1; echo "VLESS 端口：$port（随机生成，TCP）"; }
  [ -n "$uuid" ] || uuid=$(sing-box generate uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
  if [ -z "$privk" ] || [ -z "$pubk" ]; then
    keypair=$(sing-box generate reality-keypair) || { echo "Reality 密钥生成失败"; return 1; }
    privk=$(echo "$keypair" | awk '/PrivateKey/{print $2}')
    pubk=$(echo "$keypair" | awk '/PublicKey/{print $2}')
    [ -n "$privk" ] && [ -n "$pubk" ] || { echo "Reality 密钥解析失败"; return 1; }
  fi
  [ -n "$sid" ] || sid=$(sing-box generate rand --hex 8 2>/dev/null || openssl rand -hex 8)
  echo "$pubk" > "$SB_DIR/vless-public-key"
  chmod 644 "$SB_DIR/vless-public-key"
  cat > "$SB_FRAG_DIR/vless.json" <<EOF
{
  "type": "vless",
  "tag": "vless-in",
  "listen": "::",
  "listen_port": $port,
  "users": [
    {
      "name": "user",
      "uuid": "$uuid",
      "flow": "xtls-rprx-vision"
    }
  ],
  "tls": {
    "enabled": true,
    "server_name": "www.microsoft.com",
    "reality": {
      "enabled": true,
      "handshake": {
        "server": "www.microsoft.com",
        "server_port": 443
      },
      "private_key": "$privk",
      "short_id": ["$sid"]
    }
  }
}
EOF
  rebuild_singbox_config || return 1
  open_firewall_port tcp "$port"
  # enable --now 对已运行的服务不会重启，必须用 restart 才能让新配置生效
  systemctl enable sing-box
  systemctl restart sing-box
  sleep 1
  if systemctl is-active --quiet sing-box; then
    echo "VLESS 已启动"
    echo "VLESS 链接：$(vless_link)"
    echo "提示：VLESS-Reality（借 www.microsoft.com 伪装握手），v2rayN / Karing 导入链接直接可用。"
  else
    echo "VLESS 启动失败："; journalctl -u sing-box --no-pager | tail -20
    return 1
  fi
}

# 删除单个 sing-box 节点（tuic / vmess / vless）：删片段，剩下的重拼配置；删光了就停服务
delete_singbox_node() {
  local tag="$1"
  rm -f "$SB_FRAG_DIR/$tag.json"
  [ "$tag" = "vless" ] && rm -f "$SB_DIR/vless-public-key"
  if [ -z "$(ls -A "$SB_FRAG_DIR" 2>/dev/null)" ]; then
    systemctl disable --now sing-box 2>/dev/null || true
    rm -f "$SB_DIR/config.json"
  else
    rebuild_singbox_config && systemctl restart sing-box
  fi
  echo "$tag 已删除（sing-box 内核保留）"
}

delete_hy2() {
  systemctl disable --now hysteria-server 2>/dev/null || true
  rm -f "$HY2_DIR/config.yaml"
  nft delete table inet hysteria 2>/dev/null || true
  echo "HY2 已删除（hysteria 内核保留）"
}

delete_all() {
  systemctl disable --now hysteria-server 2>/dev/null || true
  systemctl disable --now sing-box 2>/dev/null || true
  rm -f "$HY2_DIR/config.yaml" "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
  rm -rf "$SB_FRAG_DIR"
  rm -f "$SB_DIR/config.json" "$SB_DIR/cert.pem" "$SB_DIR/key.pem" "$SB_DIR/vless-public-key"
  nft delete table inet hysteria 2>/dev/null || true
  echo "全部节点已删除，hysteria / sing-box 内核已保留，可随时重新安装。"
}

# 全部清除：节点、内核、配置、证书、脚本、ht 快捷方式全部删掉，回到没装过的状态
purge_all() {
  echo "警告：全部清除将删除所有节点、hysteria / sing-box 内核、全部配置和证书，"
  echo "以及本脚本和 ht 快捷方式。删完机器上不留任何节点痕迹，此操作不可恢复。"
  read -rp "确认全部清除？输入 yes 继续：" ans
  [ "$ans" = "yes" ] || { echo "已取消"; return; }
  delete_all >/dev/null 2>&1
  systemctl disable --now hysteria-server sing-box >/dev/null 2>&1 || true
  apt-get purge -y -qq hysteria sing-box >/dev/null 2>&1 || true
  rm -f /usr/bin/hysteria /usr/local/bin/hysteria /usr/bin/sing-box /usr/local/bin/sing-box
  rm -rf "$HY2_DIR" "$SB_DIR"
  rm -f /etc/systemd/system/hysteria-server.service /etc/systemd/system/sing-box.service
  rm -rf /etc/systemd/system/hysteria-server.service.d /etc/systemd/system/sing-box.service.d
  rm -f /etc/apt/sources.list.d/*hysteria* /etc/apt/sources.list.d/*hy2* \
        /etc/apt/sources.list.d/*sing-box* /etc/apt/sources.list.d/*sagernet*
  systemctl daemon-reload >/dev/null 2>&1 || true
  rm -f /usr/local/bin/ht "$DOMAIN_FILE"
  echo "全部清除完成：节点、内核、配置、证书、脚本均已删除。"
  rm -f /root/node-manager.sh
  exit 0
}

change_domain() {
  local new_domain f
  read -rp "请输入新域名（如 node.example.com）：" new_domain
  new_domain=$(echo "$new_domain" | tr -d ' ')
  [ -n "$new_domain" ] || { echo "域名不能为空"; return 1; }
  case "$new_domain" in *.*) ;; *) echo "域名格式不对"; return 1;; esac
  DOMAIN="$new_domain"
  echo "$DOMAIN" > "$DOMAIN_FILE"
  echo "正在按新域名重新签发证书..."
  gen_cert || return 1
  sync_cert_to_singbox 2>/dev/null || true
  if [ -d "$SB_FRAG_DIR" ]; then
    for f in "$SB_FRAG_DIR"/*.json; do
      [ -f "$f" ] || continue
      jq --arg d "$DOMAIN" 'if (.tls.certificate_path != null) then .tls.server_name = $d else . end' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    done
    rebuild_singbox_config 2>/dev/null && systemctl restart sing-box 2>/dev/null
  fi
  systemctl restart hysteria-server 2>/dev/null || true
  echo "域名已换成 $DOMAIN，服务已重启。"
  echo "注意：还需要在域名服务商处把 $DOMAIN 的 A 记录指向本机公网 IP，否则客户端连不上。"
  show_links
}

show_links() {
  echo "域名：$DOMAIN"
  if [ -f "$HY2_DIR/config.yaml" ]; then echo "HY2：$(hy2_link)"; fi
  if [ -f "$SB_FRAG_DIR/tuic.json" ]; then echo "TUIC：$(tuic_link)"; fi
  if [ -f "$SB_FRAG_DIR/vmess.json" ]; then echo "VMess：$(vmess_link)"; fi
  if [ -f "$SB_FRAG_DIR/vless.json" ]; then echo "VLESS：$(vless_link)"; fi
}

show_info() {
  echo "===== 节点信息 ====="
  echo "域名：$DOMAIN"
  if [ -f "$HY2_DIR/cert.pem" ]; then echo -n "证书到期："; openssl x509 -in "$HY2_DIR/cert.pem" -noout -enddate 2>/dev/null || echo "未知"; fi
  echo "--- HY2 ---"
  if systemctl is-active --quiet hysteria-server 2>/dev/null; then echo "状态：运行中"; else echo "状态：未运行/未安装"; fi
  [ -f "$HY2_DIR/config.yaml" ] && hy2_link
  echo "--- TUIC ---"
  if [ -f "$SB_FRAG_DIR/tuic.json" ]; then
    if systemctl is-active --quiet sing-box 2>/dev/null; then echo "状态：运行中"; else echo "状态：未运行"; fi
    tuic_link
  else
    echo "状态：未安装"
  fi
  echo "--- VMess ---"
  if [ -f "$SB_FRAG_DIR/vmess.json" ]; then
    if systemctl is-active --quiet sing-box 2>/dev/null; then echo "状态：运行中"; else echo "状态：未运行"; fi
    vmess_link
  else
    echo "状态：未安装"
  fi
  echo "--- VLESS ---"
  if [ -f "$SB_FRAG_DIR/vless.json" ]; then
    if systemctl is-active --quiet sing-box 2>/dev/null; then echo "状态：运行中"; else echo "状态：未运行"; fi
    vless_link
  else
    echo "状态：未安装"
  fi
}

restart_services() {
  systemctl restart hysteria-server 2>/dev/null || true
  systemctl restart sing-box 2>/dev/null || true
  echo "服务状态："
  systemctl is-active hysteria-server sing-box 2>/dev/null || true
}

renew_cert() {
  # 先停服务再换证书：sing-box 会监视证书文件自动重载，替换到一半（新证书+旧私钥）会报 private key does not match
  systemctl stop hysteria-server sing-box 2>/dev/null || true
  gen_cert || { systemctl start hysteria-server sing-box 2>/dev/null || true; return 1; }
  sync_cert_to_singbox 2>/dev/null || true
  systemctl start hysteria-server 2>/dev/null || true
  systemctl start sing-box 2>/dev/null || true
  echo "证书已更新（有效期 10 年），服务已重启，链接不变。"
}

install_menu() {
  while true; do
    echo ""
    echo "--- 安装节点 ---"
    echo "1) HY2"
    echo "2) TUIC"
    echo "3) VMess"
    echo "4) VLESS"
    echo "5) 全部安装"
    echo "0) 返回"
    read -rp "请选择：" c
    case "$c" in
      1) install_hy2 ;;
      2) install_tuic ;;
      3) install_vmess ;;
      4) install_vless ;;
      5) install_hy2; install_tuic; install_vmess; install_vless ;;
      0) return ;;
      *) echo "无效选择" ;;
    esac
  done
}

delete_menu() {
  while true; do
    echo ""
    echo "--- 删除节点（单个节点只删服务、配置、证书）---"
    echo "1) HY2"
    echo "2) TUIC"
    echo "3) VMess"
    echo "4) VLESS"
    echo "5) 删除全部节点（保留内核）"
    echo "0) 返回"
    read -rp "请选择：" c
    case "$c" in
      1) delete_hy2 ;;
      2) delete_singbox_node tuic ;;
      3) delete_singbox_node vmess ;;
      4) delete_singbox_node vless ;;
      5) delete_all ;;
      0) return ;;
      *) echo "无效选择" ;;
    esac
  done
}

main() {
  need_root
  ensure_dns
  ensure_tools
  # 一条命令下载运行（bash <(curl ...)）时 $0 是 /dev/fd，先把脚本存到 /root 再重新运行，
  # 这样 ht 快捷方式和后续更新都有固定文件
  case "$0" in
    /dev/fd/*|/proc/self/fd/*)
      if curl -fsSL -o /root/node-manager.sh https://raw.githubusercontent.com/wck166/node-manager/main/node-manager.sh; then
        chmod +x /root/node-manager.sh
        exec bash /root/node-manager.sh
      fi
      ;;
  esac
  # 自动建 ht 快捷方式：固定指向 /root/node-manager.sh（指向临时路径会在文件移动后失效）
  if [ "$(readlink -f "$0" 2>/dev/null)" != "/root/node-manager.sh" ] && [ ! -f /root/node-manager.sh ]; then
    cp "$(readlink -f "$0")" /root/node-manager.sh 2>/dev/null || true
  fi
  [ -f /root/node-manager.sh ] && chmod +x /root/node-manager.sh
  ln -sf /root/node-manager.sh /usr/local/bin/ht 2>/dev/null || true
  # 新机器首次运行（没设过域名、也没装任何节点）：先问域名，避免证书和链接指向默认域名
  if [ ! -f "$DOMAIN_FILE" ] && [ ! -f "$HY2_DIR/config.yaml" ] && [ -z "$(ls -A "$SB_FRAG_DIR" 2>/dev/null)" ]; then
    local nd
    read -rp "首次运行，请输入本机域名（A 记录须指向本机 IP，直接回车用默认 $DEFAULT_DOMAIN）：" nd
    nd=$(echo "$nd" | tr -d ' ')
    if [ -n "$nd" ]; then
      DOMAIN="$nd"
      echo "$DOMAIN" > "$DOMAIN_FILE"
      echo "域名已设为 $DOMAIN"
    fi
  fi
  # 首次运行时把整份 sing-box 配置拆成入站片段，后面查看/删除/换域名才能认出已有节点
  migrate_singbox_fragments
  while true; do
    echo ""
    echo "===== 节点管理：HY2 / TUIC / VMess / VLESS ====="
    echo "当前域名：$DOMAIN"
    echo "1) 安装节点"
    echo "2) 删除节点"
    echo "3) 换域名"
    echo "4) 查看节点信息与链接"
    echo "5) 重启服务"
    echo "6) 更新证书"
    echo "7) 全部清除（连内核和脚本一起删）"
    echo "0) 退出"
    read -rp "请选择：" c
    case "$c" in
      1) install_menu ;;
      2) delete_menu ;;
      3) change_domain ;;
      4) show_info ;;
      5) restart_services ;;
      6) renew_cert ;;
      7) purge_all ;;
      0) echo "退出"; exit 0 ;;
      *) echo "无效选择" ;;
    esac
  done
}

main
