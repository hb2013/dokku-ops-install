#!/usr/bin/env bash
# make release 将两种架构的程序和校验值打包到此脚本末尾。
set +x
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

fail() { printf '安装失败：%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail '请用 root 执行安装命令'
[[ $(uname -s) == Linux && -d /run/systemd/system ]] || fail '需要使用 systemd 的 Linux 服务器'
case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) fail '仅支持 AMD64 和 ARM64' ;;
esac
for tool in systemctl useradd runuser openssl sha256sum tar gzip flock ip ss; do
    command -v "$tool" >/dev/null || fail "缺少 $tool"
done
command -v curl >/dev/null || command -v wget >/dev/null || fail '需要 curl 或 wget'

bin=/usr/local/bin/dokku-ops
worker=/var/lib/dokku-ops
web=/var/lib/dokku-ops-web
socket=/run/dokku-ops/worker.sock
units=/etc/systemd/system
user=dokku-ops
port=${DOKKU_OPS_PORT:-9077}
[[ $port =~ ^[1-9][0-9]{3,4}$ ]] && ((port >= 1024 && port <= 65535)) || fail '端口范围为 1024 到 65535'
host=${DOKKU_OPS_HOST:-}
if [[ -z $host ]]; then
    host=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}' || :)
    host=${host:-127.0.0.1}
fi
[[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || fail 'DOKKU_OPS_HOST 须为 IPv4 地址或域名'
san=IP:127.0.0.1
if [[ $host != 127.0.0.1 ]]; then
    if [[ $host =~ ^[0-9.]+$ ]]; then san+=,IP:$host; else san+=,DNS:$host; fi
fi
exec 9>/run/dokku-ops-install.lock
flock -n 9 || fail '另一个安装正在进行'
tmp=$(mktemp -d /run/dokku-ops-install.XXXXXXXX)
created=0
cleanup() {
    local rc=$?
    if ((created)); then
        systemctl disable --now dokku-ops.service dokku-ops-worker.service >/dev/null 2>&1 || :
        rm -f "$units"/dokku-ops{,-worker}.service "$bin"
        systemctl daemon-reload || :
        rm -rf "$worker" "$web"
        userdel "$user" || :
    fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

show_address() {
    printf '面板地址  https://%s:%s/\n' "$host" "$port"
    printf '证书指纹  %s\n' "$(openssl x509 -in "$web/tls.crt" -noout -fingerprint -sha256 | cut -d= -f2)"
}
if [[ -f $worker/installed && -f $web/account.json && -x $bin ]]; then
    read -r host port < "$worker/installed"
    systemctl start dokku-ops-worker.service dokku-ops.service
    systemctl is-active --quiet dokku-ops.service && systemctl is-active --quiet dokku-ops-worker.service || fail '面板启动失败'
    echo '面板已安装，使用原账号和密码登录。'
    show_address
    printf '重设密码  runuser -u %s -- %s -data %s passwd elive\n' "$user" "$bin" "$web"
    exit 0
fi
for path in "$bin" "$worker" "$web" "$units"/dokku-ops{,-worker}.service /run/dokku-ops; do
    [[ ! -e $path && ! -L $path ]] || fail "已有文件 $path，请先检查现有安装"
done
if getent passwd "$user" >/dev/null || getent group "$user" >/dev/null; then
    fail "系统账号或组 $user 已存在"
fi
[[ -z $(ss -Hlt "sport = :$port") ]] || fail "端口 $port 已占用，可用 DOKKU_OPS_PORT 指定其他端口"

echo "1/4 正在校验 Linux $arch 安装包"
file=dokku-ops-linux-$arch
line=$(awk '/^__DOKKU_OPS_ARCHIVE__$/ {print NR+1; exit}' "$0")
[[ -n $line ]] || fail '请使用 make release 生成的完整安装文件'
tail -n +"$line" "$0" | tar -xzf - -C "$tmp" --no-same-owner SHA256SUMS "$file"
(cd "$tmp" && grep -F "  $file" SHA256SUMS | sha256sum -c -) || fail '二进制校验失败'

echo '2/4 正在创建面板账号和 HTTPS 证书'
useradd --system --user-group --no-create-home --home-dir "$web" --shell /usr/sbin/nologin "$user"
created=1
install -m 0755 "$tmp/$file" "$bin"
install -d -m 0700 "$worker"
install -d -m 0700 -o "$user" -g "$user" "$web"
password=$(openssl rand -hex 16)
printf '%s\n' "$password" | runuser -u "$user" -- "$bin" -data "$web" passwd elive
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=$host" -addext "subjectAltName=$san" -addext 'basicConstraints=critical,CA:FALSE' \
    -keyout "$web/tls.key" -out "$web/tls.crt" 2>"$tmp/tls.log" || fail '生成 HTTPS 证书失败'
chown "$user:$user" "$web"/tls.{crt,key}

echo '3/4 正在配置开机启动'
cat > "$units/dokku-ops-worker.service" <<UNIT
[Unit]
Description=Dokku Ops worker
After=network.target

[Service]
Type=exec
RuntimeDirectory=dokku-ops
UMask=0077
ExecStart=$bin -data $worker -socket $socket -uid $(id -u "$user") worker
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
cat > "$units/dokku-ops.service" <<UNIT
[Unit]
Description=Dokku Ops web panel
Requires=dokku-ops-worker.service
After=dokku-ops-worker.service

[Service]
Type=exec
User=$user
Group=$user
UMask=0077
NoNewPrivileges=yes
ExecStart=$bin -data $web -socket $socket -listen 0.0.0.0:$port -tls-cert $web/tls.crt -tls-key $web/tls.key serve
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$units"/dokku-ops{,-worker}.service
systemctl daemon-reload
systemctl enable --now dokku-ops-worker.service dokku-ops.service

echo '4/4 正在验证登录和后台连接'
request() {
    local endpoint=$1
    if command -v curl >/dev/null; then
        curl -fsS --noproxy '*' --max-time 5 --cacert "$web/tls.crt" -H 'X-Ops: 1' \
            -b "$tmp/cookies" -c "$tmp/cookies" --data-binary @- "https://127.0.0.1:$port/$endpoint"
    else
        cat > "$tmp/request"
        wget -qO- --no-proxy --tries=1 --timeout=5 --ca-certificate="$web/tls.crt" --header='X-Ops: 1' \
            --load-cookies="$tmp/cookies" --save-cookies="$tmp/cookies" --keep-session-cookies \
            --post-file="$tmp/request" "https://127.0.0.1:$port/$endpoint"
    fi
}
touch "$tmp/cookies"
for i in {1..20}; do
    if [[ -S $socket ]] && printf '{"Username":"elive","Password":"%s"}' "$password" | request login 2>/dev/null | grep -qx true; then
        break
    fi
    sleep 1
done
printf '{"Action":"status"}' | request api | grep -F '"Config":' >/dev/null || fail '面板或后台连接验证失败'
printf '%s %s\n' "$host" "$port" > "$worker/installed"
created=0
echo 'Dokku Ops 安装成功'
show_address
printf '登录账号  elive\n登录密码  %s\n' "$password"
echo '请保存密码。首次访问时请核对自签名证书的 SHA-256 指纹。'
exit 0
