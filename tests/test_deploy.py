"""Проверка содержимого архива deploy.sh без сети и реальных настроек."""
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class DeployArchive(unittest.TestCase):
    def setUp(self):
        workdir = tempfile.TemporaryDirectory()
        self.addCleanup(workdir.cleanup)
        tmp = workdir.name
        self.root = root = Path(tmp)
        for name in ("deploy.sh", "install.sh", "config/versions.env", "lib/common.sh", "lib/panel.py"):
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / name, root / name)
        for name in ("templates", "scripts", "site"):
            shutil.copytree(ROOT / name, root / name)
        example = (ROOT / "vpn.env.example").read_text().replace("example.com", "example.org")
        (root / "vpn.env").write_text(example + "\nLOCAL_ONLY=private-marker\n")
        for name in ("state/secrets.env", "secrets/backup.key", "private/notes.txt", ".env", "config/users.txt", "vpn.env.bak"):
            (root / name).parent.mkdir(exist_ok=True)
            (root / name).write_text("private-marker")
        # Локальная заглушка принимает архив вместо сервера.
        ssh = root / "ssh"
        ssh.write_text("""#!/bin/sh
case "$*" in
  *"id -u"*) echo 0 ;;
  *"cat /opt/vpn-installer/state/secrets.env"*) cat fixture; exit "$SSH_RESULT" ;;
  *"tar -xzf"*) cat > payload.tar.gz ;;
esac
""")
        ssh.chmod(0o700)
        self.env = {"PATH": tmp + os.pathsep + os.environ["PATH"], "HOME": tmp}

    def deploy(self, phase):
        return subprocess.run(["bash", "deploy.sh", phase], env=self.env, cwd=self.root,
                              text=True, capture_output=True, timeout=15)

    def test_only_installer_settings_are_sent(self):
        root = self.root
        result = self.deploy("panel-config")
        self.assertEqual(result.returncode, 0, result.stderr)
        with tarfile.open(root / "payload.tar.gz") as bundle:
            cfg = bundle.extractfile("vpn.env").read()
            self.assertIn(b"DOMAIN=example.org", cfg)
            self.assertIn(b"FOREIGN_HOST=foreign.example.org", cfg)
            self.assertIn(b"FOREIGN_COUNTRY_CODE=", cfg)
            self.assertNotIn(b"FOREIGN_SSH=", cfg)
            self.assertNotIn(b"RU_SSH=", cfg)
            self.assertEqual(bundle.getmember("vpn.env").mode & 0o077, 0)
            for name in ("install.sh", "templates/profiles/foreign-exit.json.tpl", "config/versions.env",
                         "lib/panel.py", "scripts/slim_geoip.py", "site/index.html"):
                self.assertIn(name, bundle.getnames())
            for item in bundle:
                if item.isfile():
                    self.assertNotIn(b"private-marker", bundle.extractfile(item).read(), item.name)

    def test_verify_preserves_local_state_if_transfer_fails(self):
        state = self.root / "state/secrets.env"
        for code, content in (("1", "partial"), ("0", ""), ("0", "RW_TOKEN=partial")):
            with self.subTest(code=code, content=content):
                (self.root / "fixture").write_text(content)
                self.env["SSH_RESULT"] = code
                result = self.deploy("verify")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(state.read_text(), "private-marker")
                self.assertEqual(list(state.parent.iterdir()), [state])

    def test_verify_replaces_local_copy_without_touching_secrets(self):
        fixture = "FOREIGN_REALITY_PRIV='fixture'\nRW_TOKEN='test'\nFIRST_CLIENT_LINK='example'\n"
        (self.root / "fixture").write_text(fixture)
        self.env["SSH_RESULT"] = "0"
        result = self.deploy("verify")
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.root / "state/secrets.env"
        self.assertEqual(state.read_text(), fixture)
        self.assertEqual(state.stat().st_mode & 0o777, 0o600)
        self.assertEqual((self.root / "secrets/backup.key").read_text(), "private-marker")
