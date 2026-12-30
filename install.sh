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
site=/etc/nginx/conf.d/dokku-ops.conf
proxyUnit=$units/dokku-ops-proxy.service
exec 9>/run/dokku-ops-install.lock
flock -n 9 || fail '另一个安装正在进行'
upgrade=0
oldHost= oldMode=ip
port=${DOKKU_OPS_PORT:-9077}
if [[ -f $worker/installed && -f $web/account.json && -x $bin ]]; then
    upgrade=1
    read -r oldHost port oldMode < "$worker/installed"
    oldMode=${oldMode:-ip}
    [[ -z ${DOKKU_OPS_PORT:-} || $DOKKU_OPS_PORT == "$port" ]] || fail "现有面板使用端口 $port"
fi
[[ $port =~ ^[1-9][0-9]{3,4}$ ]] && ((port >= 1024 && port <= 65535)) || fail '端口范围为 1024 到 65535'
host=${DOKKU_OPS_HOST:-$oldHost}
entered=
if [[ -t 0 && -z ${DOKKU_OPS_HOST:-} ]]; then
    prompt='面板域名（可选，直接回车使用 IP 加端口）'
    if ((upgrade)); then prompt="面板域名（可选，直接回车保留当前地址 $oldHost）"; fi
    read -r -p "$prompt： " entered
    host=${entered:-$host}
fi
host=${host,,}
if [[ -z $host ]]; then
    host=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}' || :)
    host=${host:-127.0.0.1}
fi
mode=ip
if [[ $host =~ ^[0-9.]+$ ]]; then
    [[ $host =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail '请输入有效 IPv4 地址'
    [[ $oldMode == ip ]] || fail '已有域名反代，请保留现有域名或输入新域名'
else
    [[ ${#host} -le 253 && $host =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ ]] || fail '请只输入域名，例如 panel.example.com'
    mode=${DOKKU_OPS_PROXY:-https}
    if [[ $host == "$oldHost" && $oldMode != ip && -z ${DOKKU_OPS_PROXY:-} ]]; then mode=$oldMode; fi
    if [[ -t 0 && -z ${DOKKU_OPS_PROXY:-} && ( -n $entered || $oldMode == ip ) ]]; then
        echo '1. HTTPS 回源（443，默认）'
        echo '2. Cloudflare 灵活模式（HTTP 80，回源流量为明文）'
        default=1
        if [[ $mode == cloudflare ]]; then default=2; fi
        read -r -p "选择回源方式 [默认 $default]： " choice
        choice=${choice:-$default}
        case $choice in
            1) mode=https ;;
            2) mode=cloudflare ;;
            *) fail '请选择 1 或 2' ;;
        esac
    fi
    [[ $mode == https || $mode == cloudflare ]] || fail 'DOKKU_OPS_PROXY 可选 https 或 cloudflare'
fi
listen=0.0.0.0
if [[ $mode != ip ]]; then listen=127.0.0.1; fi
if ((!upgrade)); then
    for path in "$bin" "$worker" "$web" "$units"/dokku-ops{,-worker}.service /run/dokku-ops; do
        [[ ! -e $path && ! -L $path ]] || fail "已有文件 $path，请先检查现有安装"
    done
    if getent passwd "$user" >/dev/null || getent group "$user" >/dev/null; then
        fail "系统账号或组 $user 已存在"
    fi
    [[ -z $(ss -Hlt "sport = :$port") ]] || fail "端口 $port 已占用，可用 DOKKU_OPS_PORT 指定其他端口"
fi
if [[ $mode != ip ]]; then
    for path in "$site" "$proxyUnit"; do
        if [[ -e $path || -L $path ]]; then
            [[ $oldMode != ip && ! -L $path ]] && grep -qx '# Managed by Dokku Ops' "$path" || fail "已有外部配置 $path"
        fi
    done
    if command -v nginx >/dev/null; then
        nginx -t -q || fail 'Nginx 配置检查失败'
        nginx -T 2>/dev/null | awk -v site="$site:" -v domain="$host" '
          /^# configuration file / { own = ($4 == site) }
          !own && $1=="server_name" { for(i=2;i<=NF;i++) { sub(/;$/, "", $i); if(tolower($i)==domain) exit 1 } }
        ' || fail "域名 $host 已由其他站点使用"
    elif [[ $oldMode == ip ]]; then
        [[ -z $(ss -Hlt 'sport = :80') ]] || fail '80 端口已被其他服务占用'
        [[ $mode != https || -z $(ss -Hlt 'sport = :443') ]] || fail '443 端口已被其他服务占用'
    fi
fi

tmp=$(mktemp -d /run/dokku-ops-install.XXXXXXXX)
created=0
changing=0
rollbackFiles=("$bin" "$units/dokku-ops.service" "$units/dokku-ops-worker.service")
if [[ $mode != ip ]]; then
    rollbackFiles+=("$site" "$proxyUnit" "$worker/origin.crt" "$web/domain.crt" "$web/domain.key" "$web/tls.crt" "$web/tls.key")
fi
cleanup() {
    local rc=$?
    set +e
    if ((changing)); then
        if [[ $mode != ip ]]; then systemctl disable --now dokku-ops-proxy.service >/dev/null 2>&1; fi
        systemctl stop dokku-ops.service dokku-ops-worker.service >/dev/null 2>&1
        if ((created)); then
            systemctl disable dokku-ops.service dokku-ops-worker.service >/dev/null 2>&1
        fi
        for path in "${rollbackFiles[@]}"; do
            if [[ -e $tmp/old$path ]]; then
                cp -p "$tmp/old$path" "$path"
            else
                rm -f "$path"
            fi
        done
        systemctl daemon-reload
        if [[ $mode != ip ]] && systemctl is-active --quiet nginx; then systemctl reload nginx; fi
        if ((upgrade)); then
            systemctl start dokku-ops-worker.service dokku-ops.service
            if [[ -f $proxyUnit ]]; then systemctl enable --now dokku-ops-proxy.service; fi
        elif ((created)); then
            rm -rf "$worker" "$web"
            userdel "$user"
        fi
    fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

echo "1/4 正在校验 Linux $arch 安装包"
file=dokku-ops-linux-$arch
line=$(awk '/^__DOKKU_OPS_ARCHIVE__$/ {print NR+1; exit}' "$0")
[[ -n $line ]] || fail '请使用 make release 生成的完整安装文件'
tail -n +"$line" "$0" | tar -xzf - -C "$tmp" --no-same-owner SHA256SUMS "$file"
(cd "$tmp" && grep -F "  $file" SHA256SUMS | sha256sum -c -) || fail '二进制校验失败'

certificate() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj '/CN=Dokku Ops' -addext "subjectAltName=$2" -addext 'basicConstraints=critical,CA:FALSE' \
        -keyout "$1.key" -out "$1.crt" 2>"$tmp/tls.log" || fail '生成 HTTPS 证书失败'
    chown "$user:$user" "$1".{crt,key}
}

echo '2/4 正在准备面板和访问地址'
if ((upgrade)); then
    for path in "${rollbackFiles[@]}"; do
        if [[ -f $path ]]; then
            mkdir -p "$tmp/old$(dirname "$path")"
            cp -p "$path" "$tmp/old$path"
        fi
    done
    exec 8>"$worker/operation.lock"
    flock -n 8 || fail '后台有任务正在执行，请完成后重试'
    changing=1
    systemctl stop dokku-ops.service dokku-ops-worker.service
    flock -u 8
    echo '保留已有账号、密码和数据，更新面板程序'
else
    useradd --system --user-group --no-create-home --home-dir "$web" --shell /usr/sbin/nologin "$user"
    created=1
    changing=1
    install -d -m 0700 "$worker"
    install -d -m 0700 -o "$user" -g "$user" "$web"
    san=IP:127.0.0.1,DNS:localhost
    if [[ $mode == ip && $host != 127.0.0.1 ]]; then san+=,IP:$host; fi
    certificate "$web/tls" "$san"
fi
if [[ $mode != ip ]] && ! openssl x509 -in "$web/tls.crt" -noout -ext subjectAltName | grep -Fq 'DNS:localhost'; then
    certificate "$web/tls" 'IP:127.0.0.1,DNS:localhost'
fi
install -m 0755 "$tmp/$file" "$bin.new"
mv -f "$bin.new" "$bin"
if ((created)); then
    password=$(openssl rand -hex 16)
    printf '%s\n' "$password" | runuser -u "$user" -- "$bin" -data "$web" passwd elive
fi

echo '3/4 正在配置开机启动和访问方式'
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
ExecStart=$bin -data $web -socket $socket -listen $listen:$port -tls-cert $web/tls.crt -tls-key $web/tls.key serve
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$units"/dokku-ops{,-worker}.service
systemctl daemon-reload
systemctl enable --now dokku-ops-worker.service dokku-ops.service

if [[ $mode != ip ]]; then
    mkdir -p -m 0755 /etc/nginx/conf.d
    install -m 0644 "$web/tls.crt" "$worker/origin.crt"
    tlsArgs=
    if [[ $mode == https ]]; then
        if [[ $host != "$oldHost" || ! -f $web/domain.crt || ! -f $web/domain.key ]]; then
            certificate "$web/domain" "DNS:$host"
        fi
        tlsArgs="-tls-cert $web/domain.crt -tls-key $web/domain.key"
    fi
    {
        echo '# Managed by Dokku Ops'
        if [[ $mode == https ]]; then
            cat <<NGINX
server {
    listen 80;
    server_name $host;
    return 308 https://$host\$request_uri;
}
server {
    listen 443 ssl;
    ssl_certificate $web/domain.crt;
    ssl_certificate_key $web/domain.key;
NGINX
        else
            cat <<'NGINX'
server {
    listen 80;
    if ($http_x_forwarded_proto != https) { return 403; }
NGINX
        fi
        cat <<NGINX
    server_name $host;
    client_max_body_size 2m;
    location / {
        proxy_pass https://127.0.0.1:$port;
        proxy_ssl_trusted_certificate $worker/origin.crt;
        proxy_ssl_name localhost;
        proxy_ssl_verify on;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_read_timeout 130s;
        proxy_buffering off;
    }
}
NGINX
    } > "$site"
    chmod 0644 "$site"
    if command -v nginx >/dev/null; then
        nginx -t -q || fail '反代配置验证失败'
        if [[ -f $proxyUnit ]]; then
            systemctl disable --now dokku-ops-proxy.service
            rm -f "$proxyUnit"
            systemctl daemon-reload
        fi
        if systemctl is-active --quiet nginx; then
            systemctl reload nginx
        else
            systemctl enable --now nginx
        fi
    else
        cat > "$proxyUnit" <<UNIT
# Managed by Dokku Ops
[Unit]
Description=Dokku Ops domain proxy
Requires=dokku-ops.service
After=dokku-ops.service
Before=nginx.service
Conflicts=nginx.service
ConditionPathExists=!/usr/sbin/nginx

[Service]
Type=exec
User=$user
Group=$user
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ExecStart=$bin -data $web -listen 127.0.0.1:$port -proxy-domain $host $tlsArgs proxy
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
        chmod 0644 "$proxyUnit"
        systemctl daemon-reload
        systemctl enable dokku-ops-proxy.service
        systemctl restart dokku-ops-proxy.service
    fi
fi

echo '4/4 正在验证面板和后台连接'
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
checkProxy() {
    case $mode in
        ip) return 0 ;;
        cloudflare)
            if command -v curl >/dev/null; then
                curl -fsS --noproxy '*' --max-time 5 -H "Host: $host" -H 'X-Forwarded-Proto: https' http://127.0.0.1/
            else
                wget -qO- --no-proxy --tries=1 --timeout=5 --header="Host: $host" --header='X-Forwarded-Proto: https' http://127.0.0.1/
            fi ;;
        https)
            printf 'GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$host" |
                openssl s_client -quiet -connect 127.0.0.1:443 -servername "$host" -verify_hostname "$host" \
                    -verify_return_error -CAfile "$web/domain.crt" 2>/dev/null ;;
    esac
}
touch "$tmp/cookies"
ready=0
for i in {1..20}; do
    if [[ -S $socket ]] && request session </dev/null 2>/dev/null | grep -qx false; then
        if [[ $mode == ip ]] || checkProxy 2>/dev/null | grep -F 'Dokku Ops' >/dev/null; then
            ready=1
            break
        fi
    fi
    sleep 1
done
((ready)) || fail '面板或反代验证失败，已恢复原配置'
if ((created)); then
    printf '{"Username":"elive","Password":"%s"}' "$password" | request login | grep -qx true || fail '登录验证失败'
    printf '{"Action":"status"}' | request api | grep -F '"Config":' >/dev/null || fail '后台连接验证失败'
fi
printf '%s %s %s\n' "$host" "$port" "$mode" > "$worker/installed"
changing=0
echo 'Dokku Ops 安装成功'
if [[ $mode == ip ]]; then
    printf '面板地址  https://%s:%s/\n' "$host" "$port"
    cert=$web/tls.crt
else
    printf '面板地址  https://%s/\n' "$host"
    cert=$web/domain.crt
fi
if [[ $mode == cloudflare ]]; then
    echo '请在 Cloudflare 开启 DNS 代理，设置灵活模式和始终使用 HTTPS。源站使用 HTTP 80。'
else
    printf '自签名证书指纹  %s\n' "$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2)"
fi
if ((created)); then
    printf '登录账号  elive\n登录密码  %s\n' "$password"
    echo '请保存密码。'
else
    echo '请使用原账号和密码登录。'
    printf '重设密码  runuser -u %s -- %s -data %s passwd elive\n' "$user" "$bin" "$web"
fi
exit 0
