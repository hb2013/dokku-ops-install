# Dokku Ops 一键安装

在使用 systemd 的 Linux 服务器上以 root 执行。AMD64 和 ARM64 共用同一条命令，自动选择对应的程序。

```sh
f=$(mktemp) && { if command -v curl >/dev/null; then curl -fL 'https://github.com/hb2013/dokku-ops-install/releases/latest/download/install.sh' -o "$f"; else wget -O "$f" 'https://github.com/hb2013/dokku-ops-install/releases/latest/download/install.sh'; fi; } && bash "$f" && rm -f "$f"
```

首次安装会启动面板和后台服务，设置开机启动，并在登录验证通过后显示地址、账号 `elive` 和随机密码。请保存密码。再次执行会更新程序，保留原账号、密码、配置和数据，无需先卸载。

面板域名可选。首次安装直接回车使用 `https://服务器IP:9077/`，再次安装直接回车保留原地址。使用域名时请先将 DNS 指向服务器。输入面板域名后，安装程序会自动配置反代，面板端口仅监听本机。

- 选择 1 使用 HTTPS 回源，开放 80 和 443。首次直接访问时核对安装时显示的自签名证书指纹。
- 选择 2 使用 Cloudflare 灵活模式，开启 DNS 代理和“始终使用 HTTPS”。源站只需允许 Cloudflare 访问 80 端口。浏览器到 Cloudflare 是 HTTPS，Cloudflare 到源站是明文 HTTP。

也可以用 `DOKKU_OPS_HOST` 指定公网 IPv4 地址或域名，用 `DOKKU_OPS_PROXY` 指定 `https` 或 `cloudflare`。首次安装可设置 `DOKKU_OPS_PORT` 更改面板端口。

新装面板的存储、备份计划和通知配置为空。登录后可在「服务器」检测当前环境或安装 Dokku。

需要 Bash、systemd、OpenSSL、iproute2、curl 或 wget 及常用系统工具。可在 [Release](https://github.com/hb2013/dokku-ops-install/releases/latest) 下载完整安装文件 `install.sh` 和校验文件 `install.sh.sha256`。本仓库的 `install.sh` 是打包前的脚本源码。

忘记密码时在服务器上以 root 执行以下命令，按提示输入两次新密码。

```sh
runuser -u dokku-ops -- /usr/local/bin/dokku-ops -data /var/lib/dokku-ops-web passwd elive
```
