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
    def test_only_installer_settings_are_sent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("deploy.sh", "install.sh", "config/versions.env", "lib/common.sh", "lib/panel.py"):
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / name, root / name)
            for name in ("templates", "scripts", "site"):
                shutil.copytree(ROOT / name, root / name)
            example = (ROOT / "vpn.env.example").read_text().replace("example.com", "example.org")
            (root / "vpn.env").write_text(example + "\nLOCAL_ONLY=private-marker\n")
            for name in ("state/secrets.env", "secrets/backup.key", ".env", "config/users.txt", "vpn.env.bak"):
                (root / name).parent.mkdir(exist_ok=True)
                (root / name).write_text("private-marker")
            # Локальная заглушка принимает архив вместо сервера.
            ssh = root / "ssh"
            ssh.write_text("""#!/bin/sh
case "$*" in
  *"id -u"*) echo 0 ;;
  *"tar -xzf"*) cat > payload.tar.gz ;;
esac
""")
            ssh.chmod(0o700)
            env = {"PATH": tmp + os.pathsep + os.environ["PATH"], "HOME": tmp}
            result = subprocess.run(["bash", "deploy.sh", "panel-config"], env=env, cwd=root,
                                    text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            with tarfile.open(root / "payload.tar.gz") as bundle:
                cfg = bundle.extractfile("vpn.env").read()
                self.assertIn(b"DOMAIN=example.org", cfg)
                self.assertNotIn(b"RU_SSH=", cfg)
                self.assertEqual(bundle.getmember("vpn.env").mode & 0o077, 0)
                for name in ("install.sh", "templates/profiles/nl-exit.json.tpl", "config/versions.env",
                             "lib/panel.py", "scripts/slim_geoip.py", "site/index.html"):
                    self.assertIn(name, bundle.getnames())
                for item in bundle:
                    if item.isfile():
                        self.assertNotIn(b"private-marker", bundle.extractfile(item).read(), item.name)
