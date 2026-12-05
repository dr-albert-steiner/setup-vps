"""Exercise the server's state and lockout checks without changing the host."""
import os
import base64
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


def shell_path(path):
    value = pathlib.Path(path).as_posix()
    if len(value) > 2 and value[1] == ":":
        return "/" + value[0].lower() + value[2:]
    return value


@unittest.skipUnless(BASH, "bash is required")
class ServerStateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=ROOT)
        self.root = pathlib.Path(self.temp.name)
        self.addCleanup(self.temp.cleanup)
        self.state = self.root / "state"
        self.state.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.root / "ssh").mkdir()
        (self.root / "apt").mkdir()
        (self.root / "sudoers").mkdir()
        (self.root / "home" / ".ssh").mkdir(parents=True)
        (self.root / "home" / ".ssh" / "authorized_keys").write_text('key\n', encoding="utf-8")
        (self.root / "ufw").write_text('IPV6=no\n', encoding="utf-8")
        (self.root / "boot").write_text('boot-one\n', encoding="utf-8")
        (self.state / "admin").write_text('alice\n', encoding="utf-8")
        (self.state / "phase").write_text('prepared\n', encoding="utf-8")
        self.log = self.root / "calls"
        self.make_command("sshd", '''
if [ "$1" = -T ]; then
  echo "permitrootlogin ${SSHD_ROOT_MODE:-no}"
  echo "passwordauthentication no"
  echo "kbdinteractiveauthentication no"
fi
''')
        self.make_command("ufw", '''
echo "ufw $*" >> "$TEST_LOG"
if [ "$1" = status ]; then
  echo 'Status: active'
  if [ "${UFW_DENY:-0}" = 1 ]; then echo '22/tcp DENY Anywhere'; fi
  for port in 2222 80 443 8080; do
    echo "$port/tcp ALLOW Anywhere"
    echo "$port/tcp (v6) ALLOW Anywhere (v6)"
  done
fi
''')
        self.make_command("id", 'if [ "$1" = missing ]; then exit 1; fi\nif [ "$1" = -nG ]; then echo "alice sudo"; fi\n')
        self.make_command("getent", 'echo "alice:x:1000:1000::${TEST_HOME}:/bin/bash"\n')
        self.make_command("ssh-keygen", ':\n')
        self.make_command("install", 'if [ "$1" = -d ]; then mkdir -p "${@: -1}"; else cp "${@: -2:1}" "${@: -1}"; fi\n')
        self.make_command("chown", ':\n')
        self.make_command("chmod", ':\n')
        self.make_command("usermod", 'echo "usermod $*" >> "$TEST_LOG"\n')
        self.make_command("visudo", ':\n')
        self.make_command("runuser", 'exit 1\n')
        self.make_command("apt-config", '''
echo 'APT::Periodic::Update-Package-Lists "1";'
echo 'APT::Periodic::Unattended-Upgrade "1";'
echo 'Unattended-Upgrade::Automatic-Reboot "true";'
echo 'Unattended-Upgrade::Automatic-Reboot-Time "03:00";'
''')
        self.make_command("systemctl", '''
echo "systemctl $*" >> "$TEST_LOG"
if [ "$1" = is-active ]; then exit 1; fi
''')
        self.make_command("systemd-run", 'echo "systemd-run $*" >> "$TEST_LOG"\n')
        self.make_command("chpasswd", 'cat > "$TEST_PASSWORD_CAPTURE"\n')
        source = (ROOT / "vps-setup-server.sh").read_text(encoding="utf-8")
        source = re.sub(r"check_system\(\) \{.*?\n\}\nvalid_name\(\)",
                        "check_system() { :; }\nvalid_name()", source, flags=re.S)
        for old, new in [
            ("/var/lib/vps-setup", self.state),
            ("/etc/ssh/sshd_config.d", self.root / "ssh"),
            ("/etc/default/ufw", self.root / "ufw"),
            ("/etc/apt/apt.conf.d", self.root / "apt"),
            ("/etc/sudoers.d", self.root / "sudoers"),
            ("/proc/sys/kernel/random/boot_id", self.root / "boot"),
            ("/usr/sbin/sshd", self.bin / "sshd"),
        ]:
            source = source.replace(old, shell_path(new))
        self.script = self.root / "server.sh"
        self.script.write_text(source, encoding="utf-8")
        self.env = os.environ.copy()
        self.env["PATH"] = str(self.bin) + os.pathsep + self.env["PATH"]
        self.env["TEST_LOG"] = shell_path(self.log)
        self.env["TEST_HOME"] = shell_path(self.root / "home")
        self.env["TEST_PASSWORD_CAPTURE"] = shell_path(self.root / "password-input")

    def make_command(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8")
        path.chmod(0o755)

    def run_server(self, *args, env=None):
        return subprocess.run([BASH, str(self.script), *args], env=env or self.env,
                              capture_output=True, text=True, encoding="utf-8")

    def run_password_prompt(self, input_text):
        functions = self.script.read_text(encoding="utf-8").split("\ncheck_system\ncase", 1)[0]
        script = self.root / "password-test.sh"
        script.write_text(functions + "\nset_user_password alice\n", encoding="utf-8")
        return subprocess.run([BASH, str(script)], input=input_text, env=self.env,
                              capture_output=True, text=True, encoding="utf-8")

    def test_wrong_admin_never_changes_firewall(self):
        result = self.run_server("harden", "22", "bob", "none")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.state / "phase").read_text().strip(), "prepared")
        self.assertFalse(self.log.exists())

    def test_rejected_ssh_config_restores_previous_file(self):
        config = self.root / "ssh" / "00-vps-setup.conf"
        config.write_text("old configuration\n", encoding="utf-8")
        env = self.env.copy()
        env["SSHD_ROOT_MODE"] = "yes"
        result = self.run_server("harden", "22", "alice", "none", env=env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(config.read_text(encoding="utf-8"), "old configuration\n")
        self.assertNotIn("ufw allow", self.log.read_text())

    def test_completion_requires_new_boot_and_admin(self):
        result = self.run_server("harden", "2222", "alice", "8080")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.state / "phase").read_text().strip(), "reboot_pending")
        calls = self.log.read_text()
        self.assertIn("ufw allow 2222/tcp", calls)
        self.assertIn("ufw allow 8080/tcp", calls)
        self.assertIn("systemd-run", calls)
        self.assertNotEqual(self.run_server("finish", "alice").returncode, 0)
        (self.root / "boot").write_text("boot-two\n", encoding="utf-8")
        self.assertNotEqual(self.run_server("finish", "bob").returncode, 0)
        result = self.run_server("finish", "alice")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Пользователь: alice", result.stdout)
        self.assertIn("Перезагрузка после настройки: выполнена", result.stdout)
        self.assertIn("2222, 80, 443, 8080", result.stdout)
        self.assertEqual(self.run_server("status").returncode, 13)
        (self.root / "home" / ".ssh" / "authorized_keys").unlink()
        self.assertEqual(self.run_server("status").returncode, 14)

    def test_existing_deny_rules_stop_before_config_change(self):
        env = self.env.copy()
        env["UFW_DENY"] = "1"
        result = self.run_server("harden", "2222", "alice", "none", env=env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.state / "phase").read_text().strip(), "prepared")
        self.assertFalse((self.root / "ssh" / "00-vps-setup.conf").exists())

    def test_password_is_masked_and_backspace_works(self):
        result = self.run_password_prompt("ab\x7fc\nac\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("**\b \b*", result.stdout)
        self.assertIn("Новый пароль alice для sudo: ", result.stdout)
        self.assertIn("Повторите новый пароль alice: **", result.stdout)
        self.assertNotIn("ac", result.stdout)
        self.assertEqual((self.root / "password-input").read_text(encoding="utf-8"), "alice:ac\n")

    def test_mismatched_password_is_not_applied(self):
        result = self.run_password_prompt("one\ntwo\none\ntwo\none\ntwo\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "password-input").exists())
        self.assertNotIn("one", result.stdout + result.stderr)
        self.assertNotIn("two", result.stdout + result.stderr)

    def test_unicode_password_is_masked_per_character(self):
        password = "Aё中"
        result = self.run_password_prompt(password + "\n" + password + "\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Повторите новый пароль alice: ***", result.stdout)
        self.assertNotIn(password, result.stdout)
        self.assertEqual((self.root / "password-input").read_text(encoding="utf-8"), "alice:" + password + "\n")

    def test_adding_a_key_preserves_existing_keys_and_password(self):
        (self.state / "phase").write_text("complete\n", encoding="utf-8")
        keys = self.root / "home" / ".ssh" / "authorized_keys"
        keys.write_text("ssh-ed25519 AAAA existing\n", encoding="utf-8")
        key = "ssh-ed25519 BBBB colleague"
        encoded = base64.b64encode(key.encode("utf-8")).decode("ascii")
        result = self.run_server("add-key", "alice", encoded)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(keys.read_text(encoding="utf-8"), "ssh-ed25519 AAAA existing\n" + key + "\n")
        self.assertFalse((self.root / "password-input").exists())
        self.assertEqual(self.run_server("add-key", "alice", encoded).returncode, 0)
        self.assertEqual(keys.read_text(encoding="utf-8").count(key), 1)
        self.assertNotEqual(self.run_server("add-key", "missing", encoded).returncode, 0)
        self.assertFalse(self.log.exists())

    def test_creating_user_installs_multiple_keys(self):
        (self.state / "phase").write_text("complete\n", encoding="utf-8")
        keys = self.root / "home" / ".ssh" / "authorized_keys"
        keys.write_text("", encoding="utf-8")
        first = "ssh-ed25519 AAAA first"
        second = "ssh-ed25519 BBBB second"
        encoded = [base64.b64encode(key.encode("utf-8")).decode("ascii") for key in (first, second)]
        source = self.script.read_text(encoding="utf-8").replace(
            "\ncheck_system\ncase", "\nset_user_password() { :; }\ncheck_system\ncase", 1)
        self.script.write_text(source, encoding="utf-8")
        result = subprocess.run([BASH, str(self.script), "add-user", "alice", *encoded], input=b"yes\n",
                                env=self.env, capture_output=True)
        self.assertEqual(result.returncode, 0, (result.stdout + result.stderr).decode("utf-8", errors="replace"))
        self.assertEqual(keys.read_text(encoding="utf-8"), first + "\n" + second + "\n")
        self.assertIn("usermod -aG sudo alice", self.log.read_text())


if __name__ == "__main__":
    unittest.main()
