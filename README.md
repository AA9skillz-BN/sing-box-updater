# sing-box-updater

适用于通过 systemd 运行、手动安装到 `/usr/local/bin/sing-box` 的 Linux 服务端。支持 amd64 和 arm64，配置路径为 `/etc/sing-box/config.json`，服务名为 `sing-box.service`。

```bash
curl -fL https://raw.githubusercontent.com/AA9skillz-BN/sing-box-updater/main/update-sing-box.sh -o update-sing-box.sh
bash update-sing-box.sh --check
sudo bash update-sing-box.sh --apply
```

如果已用 root 登录，执行 `bash update-sing-box.sh --apply`。

`--check` 查询官方最新版。`--apply` 下载并核对官方 SHA-256，检查配置后替换二进制并重启服务。启动检查失败时恢复旧版。重启期间正在使用的连接会短暂断开。

## 中转机端口管理

在中转机以 root 下载新版并安装 `sb` 命令：

```bash
curl -fL https://raw.githubusercontent.com/AA9skillz-BN/sing-box-updater/main/update-sing-box.sh -o update-sing-box.sh &&
bash update-sing-box.sh --install-sb
sb
```

输入 1 修改 Reality 主端口，输入 2 修改 Hysteria2 主端口，输入 3 添加 Hysteria2 跳跃端口。按提示输入端口，例如 `6325,30000-35000`。选 4 查看结果，选 0 退出。之后直接输入 `sb` 打开菜单。重复安装可更新此仓库安装的 `sb`。


以 root 在中转机执行。适用于此部署的 sing-box 配置和带有 `VLESS Reality`、`Hysteria2` 注释的 IPv4 nftables 规则。

| 命令 | 用途 |
|---|---|
| `bash update-sing-box.sh --ports` | 查看监听端口、跳跃端口及 v2rayN 的 `mport` 值 |
| `bash update-sing-box.sh --set-port reality 34857` | 修改 Reality 的 TCP 监听端口和主机防火墙 |
| `bash update-sing-box.sh --set-port hysteria2 14570` | 修改 Hysteria2 的 UDP 监听端口、防火墙及现有跳跃映射的目标 |
| `bash update-sing-box.sh --add-hop '6325,30000-35000'` | 添加单个端口和范围，合并现有跳跃规则 |
| `bash update-sing-box.sh --set-hop '6325,30000-35000'` | 用给定端口替换全部额外跳跃端口 |
| `bash update-sing-box.sh --set-hop none` | 清空额外跳跃端口 |

更换主端口前，在云安全组放行新端口，并在操作后更新客户端。启用跳跃时，云安全组需放行相应的 UDP 端口和范围，客户端也需配置跳跃端口。端口管理只应用于中转机。更改主端口会短暂重启服务，单独调整跳跃只更新 nftables。

参考 [sing-box-yg 的端口管理方式](https://github.com/yonggekkk/sing-box-yg)。
