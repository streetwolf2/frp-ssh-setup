"""Exercise the actual installer entry point with isolated paths and mock relay/systemd.

No root access, actual SSH login, real system services, or network are needed.
Run with python3 -m unittest discover -s tests -v (requires cryptography).
"""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from cryptography.hazmat.primitives import serialization as ser
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

SOURCE = Path(__file__).resolve().parents[1] / "install-frp-ssh.sh"
TOKEN = "a" * 64

# All external stateful operations are simulated. Real shell control flow,
# files, modes, key decoding, configuration generation and key comparison run.
MOCK = r'''#!/usr/bin/env python3
import os, pathlib, subprocess, sys
args = sys.argv[1:]
command = pathlib.Path(sys.argv[0]).name
root = pathlib.Path(os.environ["TEST_ROOT"])
failure = os.environ.get("FAIL_AT", "")
account = root / "account"
active = root / "active"
keyscan = "localhost ssh-ed25519 " + os.environ["TEST_PIN"]
def stop(code=0):
    sys.exit(code)
if command == "ssh":
    op = args[-1]
    if op == "enroll":
        with (root / "enroll.log").open("a") as file:
            file.write("enroll\n")
        if (root / "enroll.log").read_text().count("enroll") != 1:
            stop(1)
        print((root / "grant.json").read_text())
    elif op == "ping":
        print("frp-gateway-ok")
    elif op in ("amd64", "arm64"):
        if failure == "download":
            stop(1)
        print("mock archive")
    elif op == "check":
        if active.exists():
            print(keyscan + ("X" if failure == "wrong-key" else ""))
    else:
        stop(2)
elif command == "ssh-keyscan":
    port = args[args.index("-p") + 1]
    with (root / "ports.log").open("a") as file:
        file.write(port + "\n")
    if port != os.environ["TEST_PORT"]:
        stop(1)
    print(keyscan)
elif command == "getent":
    if not account.exists():
        stop(2)
    if args[0] == "passwd":
        print(f"frp-edge:x:123:123::{root}/installed:/usr/sbin/nologin")
    else:
        print("frp-edge:x:123:")
elif command == "useradd":
    if failure == "useradd":
        stop(1)
    account.touch()
elif command == "userdel":
    account.unlink(missing_ok=True)
elif command == "chown":
    pass
elif command == "systemctl":
    if args[0] in ("disable", "stop"):
        active.unlink(missing_ok=True)
    elif args[0] == "enable":
        if failure == "enable":
            stop(1)
        active.touch()
    elif args[0] == "is-active":
        stop(0 if active.exists() else 1)
elif command == "install":
    if failure == "edge-key" and args[-1].endswith("/edge.key"):
        stop(1)
    # Retain file modes, but don't require system users/groups or root.
    cleaned = []
    i = 0
    while i < len(args):
        if args[i] in ("-o", "-g"):
            i += 2
        else:
            cleaned.append(args[i]); i += 1
    stop(subprocess.call(["/usr/bin/install", *cleaned]))
elif command == "sha256sum":
    sys.stdin.read()
elif command == "tar":
    print("#!/bin/sh\nexit 0")
else:
    stop(2)
'''

class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="frp-recovery-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.installed = self.root / "installed"
        self.pending = self.root / "pending"
        self.units = self.root / "units"
        self.units.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()

        for name in ("ssh", "ssh-keyscan", "getent", "useradd", "userdel",
                     "chown", "systemctl", "install", "sha256sum", "tar"):
            mock = self.bin / name
            mock.write_text(MOCK)
            mock.chmod(0o755)

        source = Path(os.environ.get("FRP_TEST_SOURCE", SOURCE)).read_text()
        # Only the environment boundary is adapted, never the recovery logic.
        replacements = {
            'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin':
                f'export PATH="{self.bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"',
            '[[ $EUID == 0 ]] || fail "请用 sudo bash $0 执行。"': ': # isolated test',
            '[[ -d /run/systemd/system && $(uname -s) == Linux ]] || fail "需要由 systemd 启动的 Linux 系统。"': ': # isolated test',
            'dir=/var/lib/intranet-frp\n': f'dir="{self.installed}"\n',
            'pending=/var/lib/intranet-frp-pending\n': f'pending="{self.pending}"\n',
            'unit=/etc/systemd/system\n': f'unit="{self.units}"\n',
        }
        for old, new in replacements.items():
            self.assertEqual(source.count(old), 1, old)
            source = source.replace(old, new)
        self.script = self.root / "installer.sh"
        self.script.write_text(source)

        seed_key = Ed25519PrivateKey.generate()
        host_key = Ed25519PrivateKey.generate()
        edge_key = Ed25519PrivateKey.generate()
        seed = seed_key.private_bytes(ser.Encoding.Raw, ser.PrivateFormat.Raw, ser.NoEncryption())
        self.pin = host_key.public_key().public_bytes(ser.Encoding.OpenSSH, ser.PublicFormat.OpenSSH).decode().split()[1]
        self.edge = edge_key.private_bytes(ser.Encoding.PEM, ser.PrivateFormat.OpenSSH, ser.NoEncryption()).decode()
        self.activation = "FRP1.192-0-2-1." + self.pin + "." + base64.urlsafe_b64encode(seed).decode().rstrip("=")
        (self.root / "grant.json").write_text(json.dumps({"edge": self.edge, "token": TOKEN}))

    def run_script(self, *args, port=22, failure="", activation=False, succeeds=True):
        env = dict(os.environ, TEST_ROOT=str(self.root), TEST_PIN=self.pin,
                   TEST_PORT=str(port), FAIL_AT=failure)
        result = subprocess.run(["bash", str(self.script), *args], env=env,
                                input=(self.activation + "\n") if activation else "",
                                capture_output=True, text=True, timeout=40)
        output = result.stdout + result.stderr
        if succeeds:
            self.assertEqual(result.returncode, 0, output)
        else:
            self.assertNotEqual(result.returncode, 0, output)
        return output

    def assert_installed(self, port=22):
        self.assertEqual((self.installed / "port").read_text().strip(), str(port))
        self.assertEqual((self.installed / "edge.key").read_text(), self.edge)
        self.assertIn(f"localPort = {port}\n", (self.installed / "frpc.toml").read_text())
        self.assertIn(f'auth.token = "{TOKEN}"', (self.installed / "frpc.toml").read_text())
        self.assertFalse(self.pending.exists())
        self.assertEqual((self.root / "enroll.log").read_text(), "enroll\n")
        self.assertTrue((self.root / "active").exists())

    def test_first_install_test_and_reinstall(self):
        self.run_script(activation=True)
        self.assert_installed()
        self.run_script("--test")
        self.run_script()
        self.assert_installed()

    def test_interrupted_after_managed_marker(self):
        self.run_script("--port", "2222", port=2222, activation=True, failure="useradd", succeeds=False)
        self.assertTrue((self.installed / ".managed").exists())
        self.assertFalse((self.installed / "port").exists())
        self.assertTrue((self.pending / "edge.key").exists())
        self.run_script(port=2222)
        self.assert_installed(2222)

    def test_interrupted_mid_copy(self):
        self.run_script(activation=True, failure="edge-key", succeeds=False)
        self.assertTrue((self.installed / "frpc.toml").exists())
        self.assertFalse((self.installed / "edge.key").exists())
        self.run_script()
        self.assert_installed()

    def test_interrupted_download_preserves_custom_port(self):
        self.run_script("--port", "2222", port=2222, activation=True, failure="download", succeeds=False)
        self.assertFalse(self.installed.exists())
        self.run_script(port=2222)
        self.assert_installed(2222)

    def test_explicit_port_retry_preserves_updated_port(self):
        self.run_script(activation=True, failure="useradd", succeeds=False)
        self.run_script("--port", "2222", port=2222, failure="edge-key", succeeds=False)
        self.run_script(port=2222)
        self.assert_installed(2222)

    def test_legacy_pending_without_port_accepts_explicit_port(self):
        self.run_script("--port", "2222", port=2222, activation=True, failure="useradd", succeeds=False)
        legacy_port = self.pending / "port"
        if legacy_port.exists():
            legacy_port.unlink()
        self.run_script("--port", "2222", port=2222)
        self.assert_installed(2222)

    def test_host_key_mismatch_stops_service_and_retains_pending(self):
        output = self.run_script(activation=True, failure="wrong-key", succeeds=False)
        self.assertIn("主机公钥与本机不符", output)
        self.assertFalse((self.root / "active").exists())
        self.assertTrue((self.pending / "token").exists())
        self.run_script()
        self.assert_installed()

    def test_service_start_failure_keeps_pending(self):
        self.run_script(activation=True, failure="enable", succeeds=False)
        self.assertTrue((self.pending / "token").exists())
        self.run_script()
        self.assert_installed()

    def test_legacy_installed_credentials_without_port(self):
        self.run_script("--port", "2222", port=2222, activation=True)
        (self.installed / "port").unlink()
        self.run_script(port=2222)
        self.assert_installed(2222)

    def test_partial_pending_cleanup_uses_installed_credentials(self):
        self.run_script(activation=True)
        self.pending.mkdir()
        (self.pending / ".managed").write_text("intranet-frp-v1\n")
        (self.pending / "known_hosts").write_text("leftover\n")
        self.run_script()
        self.assert_installed()

    def test_incomplete_test_does_not_consume_code(self):
        self.run_script(activation=True, failure="useradd", succeeds=False)
        output = self.run_script("--test", succeeds=False)
        self.assertIn("尚未完成安装", output)
        self.assertEqual((self.root / "enroll.log").read_text(), "enroll\n")

    def test_unowned_directory_is_not_overwritten(self):
        self.installed.mkdir()
        (self.installed / "keep").write_text("untouched")
        self.run_script(activation=True, succeeds=False)
        self.assertEqual((self.installed / "keep").read_text(), "untouched")
        self.assertFalse((self.root / "enroll.log").exists())

    def test_uninstall_cleans_pending_after_interruption(self):
        self.run_script(activation=True, failure="useradd", succeeds=False)
        self.run_script("--uninstall")
        self.assertFalse(self.installed.exists())
        self.assertFalse(self.pending.exists())

if __name__ == "__main__":
    unittest.main()
