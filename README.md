# FRP SSH 内网端安装脚本

适用于已有配套中转机和一次性接入码的 Linux 服务器。通过出站 SSH 隧道连接中转机上的 FRP 服务，安装后从中转端回连并比对 SSH 主机公钥。仓库仅包含客户端，不提供公共中转服务。

## 安装

需要 x86_64 或 ARM64 Linux、systemd、sudo 或 root、OpenSSH 客户端、Python 3 和 cryptography 3.4 以上版本（含 3.4）。本机 SSH 服务应能从 127.0.0.1 访问，并允许向中转机发起 TCP 22 连接。

Ubuntu 22.04 及以上或 Debian 12 及以上如缺依赖，可执行 `sudo apt-get install git openssh-client python3-cryptography`。

```bash
git clone --depth 1 https://github.com/streetwolf2/frp-ssh-setup.git
cd frp-ssh-setup
sudo bash install-frp-ssh.sh
```

首次安装时在终端粘贴中转管理员私下提供的接入码，按回车。输入不回显。接入码只能兑换一次，切勿将它写入命令、日志或 GitHub Issue。请仅使用来自可信中转管理员的接入码，安装后该中转机可以访问本机的 SSH 登录入口。

若本机 SSH 端口为 2222，首次安装请用 `sudo bash install-frp-ssh.sh --port 2222`。接入凭据成功保存后，如果下载、安装文件、服务启动或回连验证中断，重新执行安装命令即可继续，无需兑换新接入码；脚本会保留所选 SSH 端口，直到安装和主机公钥校验成功后才清理待安装凭据。旧版未保存端口的中断安装请再次指定原来的 `--port`。如果兑换成功但凭据尚未保存就中断，请联系中转管理员，可能需要新的接入码。脚本校验 FRP v0.72.1 发布包的 SHA-256，创建专用服务用户和 systemd 服务，保留原有 SSH 登录配置。

## 验证和维护

```bash
sudo bash install-frp-ssh.sh --test
sudo systemctl status intranet-frp intranet-bridge.socket
sudo journalctl -u intranet-frp -n 30 --no-pager
```

输出主机指纹后，在已配置跳板的电脑执行 `ssh 用户名@intranet`，核对同一算法的指纹后再登录。自动测试不验证 SSH 用户名或密码。内网 SSH 服务看到的连接来源为 127.0.0.1，请确认本机的来源地址策略允许这种方式。

卸载客户端请在内网主机运行 `sudo bash install-frp-ssh.sh --uninstall`。卸载后重新安装需要新接入码。

## 开发测试

已安装 Python 3 和 cryptography 时，可运行：

```bash
bash -n install-frp-ssh.sh
python3 -m unittest discover -s tests -v
```

测试在临时目录执行安装脚本，模拟中转机、下载、systemd 和系统用户操作，不需要 root、真实接入码或网络。真实中转机回连仍需在目标 Linux 主机上执行 `--test` 验证。
