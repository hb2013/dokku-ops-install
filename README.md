# Dokku Ops 一键安装

在使用 systemd 的 Linux 服务器上以 root 执行。AMD64 和 ARM64 共用同一条命令，自动选择对应的程序。

```sh
f=$(mktemp) && { if command -v curl >/dev/null; then curl -fL 'https://github.com/hb2013/dokku-ops-install/releases/latest/download/install.sh' -o "$f"; else wget -O "$f" 'https://github.com/hb2013/dokku-ops-install/releases/latest/download/install.sh'; fi; } && bash "$f" && rm -f "$f"
```

首次安装会启动面板和后台服务，设置开机启动，并在登录验证通过后显示地址、账号 `elive` 和随机密码。请保存密码。再次执行会启动现有服务并保留原配置。

面板默认通过 HTTPS 监听 IPv4 端口 9077。首次访问请核对安装时显示的自签名证书指纹。云服务器需允许管理端访问该端口。若服务器通过 NAT 上网，可在安装前设置 `DOKKU_OPS_HOST` 为公网 IPv4 地址或域名。可用 `DOKKU_OPS_PORT` 更改端口。

新装面板的存储、备份计划和通知配置为空。登录后可在「服务器」检测当前环境或安装 Dokku。

需要 Bash、systemd、OpenSSL、iproute2、curl 或 wget 及常用系统工具。可在 [Release](https://github.com/hb2013/dokku-ops-install/releases/latest) 下载完整安装文件 `install.sh` 和校验文件 `install.sh.sha256`。本仓库的 `install.sh` 是打包前的脚本源码。

忘记密码时在服务器上以 root 执行以下命令，按提示输入两次新密码。

```sh
runuser -u dokku-ops -- /usr/local/bin/dokku-ops -data /var/lib/dokku-ops-web passwd elive
```
