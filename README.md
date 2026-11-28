# sing-box-updater

适用于通过 systemd 运行、手动安装到 `/usr/local/bin/sing-box` 的 Linux 服务端。支持 amd64 和 arm64，配置路径为 `/etc/sing-box/config.json`，服务名为 `sing-box.service`。

```bash
curl -fL https://raw.githubusercontent.com/AA9skillz-BN/sing-box-updater/main/update-sing-box.sh -o update-sing-box.sh
bash update-sing-box.sh --check
sudo bash update-sing-box.sh --apply
```

如果已用 root 登录，执行 `bash update-sing-box.sh --apply`。

`--check` 查询官方最新版。`--apply` 下载并核对官方 SHA-256，检查配置后替换二进制并重启服务。启动检查失败时恢复旧版。重启期间正在使用的连接会短暂断开。
