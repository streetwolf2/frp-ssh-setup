#!/usr/bin/env bash
# 首次安装时在终端粘贴一次性接入码。请勿使用 bash -x。
set +x
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
fail(){ echo "错误：$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail "请用 sudo bash $0 执行。"
[[ -d /run/systemd/system && $(uname -s) == Linux ]] || fail "需要由 systemd 启动的 Linux 系统。"
dir=/var/lib/intranet-frp
pending=/var/lib/intranet-frp-pending
unit=/etc/systemd/system
account=frp-edge
mode=install
port=22
case "${1:-}" in
 --test|--uninstall) mode=$1 ;;
 --port) port=${2:-} ;;
 "") ;;
 *) fail "用法：sudo bash $0 [--port 22 | --test | --uninstall]" ;;
esac
owned(){ [[ -f "$dir/.managed" && $(<"$dir/.managed") == intranet-frp-v1 && ! -L "$dir" ]]; }
pending_owned(){ [[ -f "$pending/.managed" && $(<"$pending/.managed") == intranet-frp-v1 && ! -L "$pending" ]]; }
pending_ready(){ pending_owned && [[ -s "$pending/edge.key" && -s "$pending/known_hosts" && -s "$pending/token" ]]; }
installed_ready(){ owned && [[ -s "$dir/edge.key" && -s "$dir/known_hosts" && -s "$dir/frpc.toml" ]]; }
clear_pending(){
 if pending_owned; then
  rm -f "$pending"/{edge.key,known_hosts,token,port,port.next}
  rm -f "$pending/.managed"
  rmdir "$pending"
 fi
}
stop_client(){
 systemctl disable --now intranet-frp.service intranet-bridge.socket >/dev/null 2>&1 || true
 systemctl stop 'intranet-bridge@*.service' 2>/dev/null || true
}
if [[ $mode == --uninstall ]]; then
 owned || fail "未找到本脚本的安装记录。"
 stop_client
 rm -f "$unit/intranet-frp.service" "$unit/intranet-bridge.socket" "$unit/intranet-bridge@.service"
 systemctl daemon-reload
 rm -f "$dir"/{edge.key,known_hosts,frpc,frpc.toml,ssh_config,port,.managed}
 rmdir "$dir" || true
 clear_pending
 if getent passwd "$account" | grep -q ":$dir:/"; then userdel "$account"; fi
 echo '已卸载内网端。原有 SSH 服务和账号保持不变。'
 exit 0
fi
for cmd in sed cp chmod chown useradd nologin ssh ssh-keyscan ssh-keygen systemctl sha256sum timeout awk sort grep tar getent install mktemp mv; do
 command -v "$cmd" >/dev/null || fail "缺少 $cmd，请先安装对应软件包（含 OpenSSH 客户端）。"
done
if [[ $mode == install && $# == 0 ]]; then
 if pending_ready && [[ -s "$pending/port" ]]; then
  port=$(<"$pending/port")
 elif owned && [[ -s "$dir/port" ]]; then
  port=$(<"$dir/port")
 elif installed_ready; then
  # 兼容旧版本在写入 port 前中断的安装。
  port=$(sed -n 's/^localPort = \([0-9][0-9]*\)$/\1/p' "$dir/frpc.toml")
 fi
fi
if [[ $mode == --test ]]; then
 installed_ready && [[ -s "$dir/port" && -s "$dir/ssh_config" ]] || fail "尚未完成安装，请重新运行安装命令。"
 port=$(<"$dir/port")
fi
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || fail 'SSH 端口应为 1–65535。'
tmp=$(mktemp -d /tmp/intranet-frp.XXXXXXXX)
trap 'rm -f "$tmp"/{enroll.key,grant,token,edge.key,known_hosts,frp.tar.gz,frpc,local.keys,remote.keys,ssh_config,scan,frpc.toml}; rmdir "$tmp" 2>/dev/null || true' EXIT
echo "[1/4] 检查本机 127.0.0.1:$port 的 SSH 主机密钥"
keys(){ awk 'NF>=3 && $2 ~ /^(ssh-|ecdsa-)/ {print $2,$3}' | sort -u; }
ssh-keyscan -T 4 -p "$port" -t ed25519,ecdsa,rsa 127.0.0.1 2>/dev/null | keys > "$tmp/local.keys" || true
[[ -s "$tmp/local.keys" ]] || fail "本机回环地址没有可验证的 SSH 服务。检查 sshd，非标准端口请用 --port 端口号。"
echo '[2/4] 验证中转服务器'
if [[ $mode == install ]]; then
 case $(uname -m) in x86_64|amd64|aarch64|arm64) ;; *) fail "不支持 $(uname -m)" ;; esac
 # 安装目录的 .managed 表示目录归属，不表示安装已经完成。
 # 只要待安装凭据完整，优先使用它们，而不是可能只写了一半的安装目录。
 if pending_ready; then
  echo '继续上次未完成的安装。'
  cp "$pending"/{edge.key,known_hosts,token} "$tmp/"
 elif installed_ready; then
  cp "$dir"/{edge.key,known_hosts} "$tmp/"
  sed -n 's/^auth.token = "\([0-9a-f]\{64\}\)"$/\1/p' "$dir/frpc.toml" > "$tmp/token"
 elif owned || pending_owned; then
  fail '安装记录存在，但保存的凭据不完整。请联系中转管理员；未尝试重新兑换接入码。'
 else
  for path in "$pending" "$dir" "$unit/intranet-frp.service" "$unit/intranet-bridge.socket" "$unit/intranet-bridge@.service"; do
   [[ ! -e $path && ! -L $path ]] || fail "已有同名路径 $path，未覆盖。"
  done
  if getent passwd "$account" >/dev/null || getent group "$account" >/dev/null; then fail '已存在同名用户或组 frp-edge。'; fi
  python3 -c 'from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey; from cryptography.hazmat.primitives.serialization import PrivateFormat; PrivateFormat.OpenSSH' 2>/dev/null || fail '请先安装 Python 3 和 python3-cryptography（3.4 或更新版本）。'
  printf '请输入一次性接入码（输入不显示，按回车确认）：' >&2
  IFS= read -rs activation || fail '未读取到接入码。请在终端运行脚本。'
  echo >&2
  printf '%s' "$activation" | python3 -c '
import base64, ipaddress, pathlib, sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives import serialization as ser
try:
    prefix, ip, pin, seed = sys.stdin.read().strip().split(".")
    ip = str(ipaddress.IPv4Address(ip.replace("-", ".")))
    if prefix != "FRP1" or len(seed) != 43 or len(pin) != 68: raise ValueError
    ser.load_ssh_public_key(("ssh-ed25519 " + pin).encode())
    key = Ed25519PrivateKey.from_private_bytes(base64.b64decode(seed+"=", altchars=b"-_", validate=True))
except Exception:
    sys.exit("接入码格式错误，请重新复制完整的一行。")
tmp = pathlib.Path(sys.argv[1])
(tmp/"known_hosts").write_text(ip+" ssh-ed25519 "+pin+"\n")
(tmp/"enroll.key").write_bytes(key.private_bytes(ser.Encoding.PEM,ser.PrivateFormat.OpenSSH,ser.NoEncryption()))
' "$tmp"
  unset activation
  host=$(awk 'NR==1{print $1}' "$tmp/known_hosts")
  echo "验证中转机 $host:22，并兑换一次性接入码"
  timeout 25 ssh -nT -F /dev/null -o BatchMode=yes -o ConnectTimeout=12 -o IdentitiesOnly=yes \
   -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o GlobalKnownHostsFile=/dev/null \
   -o UserKnownHostsFile="$tmp/known_hosts" -i "$tmp/enroll.key" "frp-ssh-gw@$host" enroll > "$tmp/grant" \
   || fail '兑换失败，请检查出站 TCP 22、接入码有效期和使用状态。'
  python3 - "$tmp" <<'PY'
import json, pathlib, re, sys
from cryptography.hazmat.primitives import serialization as ser
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
d = pathlib.Path(sys.argv[1])
try:
    grant = json.loads((d/"grant").read_bytes())
    key = grant["edge"].encode()
    if not isinstance(ser.load_ssh_private_key(key,password=None),Ed25519PrivateKey): raise ValueError
    if not re.fullmatch("[0-9a-f]{64}",grant["token"]): raise ValueError
except Exception:
    sys.exit("中转机返回的凭据无效。")
(d/"edge.key").write_bytes(key)
(d/"token").write_text(grant["token"]+"\n")
PY
  mkdir -m 700 "$pending"
  cp "$tmp"/{edge.key,known_hosts,token} "$pending/"
  printf '%s\n' "$port" > "$pending/port"
  echo intranet-frp-v1 > "$pending/.managed"
 fi
 token=$(<"$tmp/token")
 [[ $token =~ ^[0-9a-f]{64}$ ]] || fail '令牌格式无效。'
 if pending_ready; then
  # 即使显式改用 --port，后续中断也保留所选端口。
  printf '%s\n' "$port" > "$pending/port.next"
  mv -f "$pending/port.next" "$pending/port"
 fi
 host=$(awk 'NR==1{print $1}' "$tmp/known_hosts")
 chmod 600 "$tmp/edge.key"
 cat > "$tmp/ssh_config" <<EOF
Host relay
 HostName $host
 User frp-ssh-gw
 Port 22
 IdentityFile $dir/edge.key
 IdentitiesOnly yes
 UserKnownHostsFile $dir/known_hosts
 GlobalKnownHostsFile /dev/null
 StrictHostKeyChecking yes
 HostKeyAlgorithms ssh-ed25519
 BatchMode yes
 ConnectTimeout 10
 ServerAliveInterval 20
 ServerAliveCountMax 3
 RequestTTY no
 ForwardAgent no
 ClearAllForwardings yes
EOF
 sed -i "s|$dir/|$tmp/|g" "$tmp/ssh_config"
 cfg="$tmp/ssh_config"
else
 cfg="$dir/ssh_config"
fi
relay(){ timeout "$1" ssh -F "$cfg" relay "$2"; }
[[ $(relay 18 ping) == frp-gateway-ok ]] || fail "无法验证云端。请检查出站 TCP 22、专用密钥和主机指纹。"
if [[ $mode == install ]]; then
 case $(uname -m) in
  x86_64|amd64) arch=amd64; digest=2cd1ea94ad059d457d52a74a5346fa7807ed196187405e834f5547df20ee4394 ;;
  aarch64|arm64) arch=arm64; digest=3e871c34999cc25a20078fe3ccd3e58c6bdd339abe7a07320c5431cb08f0ce2d ;;
  *) fail "暂不支持 CPU 架构 $(uname -m)" ;;
 esac
 if ! owned; then
  for path in "$dir" "$unit/intranet-frp.service" "$unit/intranet-bridge.socket" "$unit/intranet-bridge@.service"; do
   [[ ! -e $path && ! -L $path ]] || fail "已有同名路径 $path，未覆盖。"
  done
  if getent passwd "$account" >/dev/null || getent group "$account" >/dev/null; then fail '已存在同名用户或组 frp-edge，未覆盖。'; fi
  if relay 10 check 2>/dev/null | keys > "$tmp/remote.keys" && [[ -s "$tmp/remote.keys" ]]; then fail '此中转入口已有 SSH 主机在线，不能同时接入第二台。'; fi
 fi
 echo "[3/4] 获取 FRP v0.72.1 ($arch)，校验 SHA-256 并安装为系统服务"
 relay 300 "$arch" > "$tmp/frp.tar.gz" || fail '从中转机获取 FRP 失败。'
 echo "$digest  $tmp/frp.tar.gz" | sha256sum -c - || fail '校验失败，未运行下载内容。'
 tar -xOzf "$tmp/frp.tar.gz" "frp_0.72.1_linux_${arch}/frpc" > "$tmp/frpc"
 chmod 700 "$tmp/frpc"
 cat > "$tmp/frpc.toml" <<EOF
serverAddr = "127.0.0.1"
serverPort = 47001
loginFailExit = false
auth.method = "token"
auth.token = "$token"
auth.additionalScopes = ["HeartBeats","NewWorkConns"]
transport.tls.enable = true
[[proxies]]
name = "intranet-ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = $port
remotePort = 6000
EOF
 if ! owned; then
  # 在同一文件系统内一次性发布带有归属标记的目录。
  stage=$(mktemp -d "${dir}.init.XXXXXXXX")
  echo intranet-frp-v1 > "$stage/.managed"
  chmod 750 "$stage"
  mv -T -n "$stage" "$dir"
  if [[ -d "$stage" ]]; then
   rm -f "$stage/.managed"
   rmdir "$stage"
   fail "已有同名路径 $dir，未覆盖。"
  fi
 fi
 if ! getent passwd "$account" >/dev/null; then useradd --system --user-group --no-create-home --home-dir "$dir" --shell "$(command -v nologin)" "$account"; fi
 getent passwd "$account" | grep -q ":$dir:/" || fail '服务账号与预期不符。'
 chown root:"$account" "$dir"
 chmod 750 "$dir"
 sed -i "s|$tmp/|$dir/|g" "$tmp/ssh_config"
 stop_client
 install -m 750 -g "$account" "$tmp/frpc" "$dir/frpc"
 for file in known_hosts ssh_config frpc.toml; do install -m 440 -g "$account" "$tmp/$file" "$dir/$file"; done
 install -m 400 -o "$account" -g "$account" "$tmp/edge.key" "$dir/edge.key"
 cfg="$dir/ssh_config"
 echo "$port" > "$dir/port"
 cat > "$unit/intranet-bridge.socket" <<'EOF'
[Unit]
Description=Loopback socket for SSH transport to FRP
[Socket]
ListenStream=127.0.0.1:47001
Accept=yes
MaxConnections=8
[Install]
WantedBy=sockets.target
EOF
 cat > "$unit/intranet-bridge@.service" <<EOF
[Unit]
Description=Restricted SSH transport to FRP
[Service]
User=$account
ExecStart=$(command -v ssh) -F $dir/ssh_config relay bridge
StandardInput=socket
StandardOutput=socket
StandardError=journal
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
PrivateTmp=yes
EOF
 cat > "$unit/intranet-frp.service" <<EOF
[Unit]
Description=FRP client for local SSH
After=network-online.target intranet-bridge.socket
Wants=network-online.target
Requires=intranet-bridge.socket
[Service]
User=$account
ExecStart=$dir/frpc -c $dir/frpc.toml
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
EOF
 chmod 644 "$unit/intranet-frp.service" "$unit/intranet-bridge.socket" "$unit/intranet-bridge@.service"
 systemctl daemon-reload
 systemctl enable --now intranet-bridge.socket intranet-frp.service
else
 echo '[3/4] 检查已安装的服务'
fi
systemctl is-active --quiet intranet-bridge.socket && systemctl is-active --quiet intranet-frp.service || fail '服务未启动，请检查 systemctl status intranet-frp intranet-bridge.socket'
echo '[4/4] 从云端穿过 FRP 回连本机 SSH，核对主机公钥'
deadline=$((SECONDS + 75))
while ((SECONDS < deadline)); do
 if relay 12 check 2>/dev/null | keys > "$tmp/remote.keys" && [[ -s "$tmp/remote.keys" ]]; then
  if grep -Fxf "$tmp/local.keys" "$tmp/remote.keys" > "$tmp/scan"; then
   # 完成服务启动和回连校验后，才清理恢复凭据。
   if [[ $mode == install ]]; then clear_pending; fi
   echo '成功：云端回连 SSH 的主机公钥与本机匹配。'
   ssh-keygen -lf "$tmp/scan"
   echo '请在已配置跳板的电脑执行 ssh 用户名@intranet，核对指纹后输入原 SSH 密码。'
   echo '本次自动检查没有验证账号密码。'
   exit 0
  fi
  stop_client
  fail '云端返回的 SSH 主机公钥与本机不符，已停止本客户端。请确认没有第二台主机使用此入口。'
 fi
 sleep 3
done
fail '尚未验证回连。请检查 journalctl -u intranet-frp -n 30，稍后使用 --test 重测。'
