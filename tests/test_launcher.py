"""Smoke test the Windows launcher with fake SSH/SCP processes."""
import os
import base64
import pathlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
POWERSHELL = shutil.which("powershell.exe")


@unittest.skipUnless(os.name == "nt" and POWERSHELL, "Windows PowerShell is required")
class LauncherTests(unittest.TestCase):
    def test_initial_setup_uses_admin_for_reboot_verification(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as temp:
            root = pathlib.Path(temp)
            cs = root / "fake.cs"
            cs.write_text(r'''
using System;
using System.Diagnostics;
using System.IO;
class Fake {
    static int Main(string[] args) {
        string command = string.Join(" ", args);
        File.AppendAllText(Environment.GetEnvironmentVariable("VPS_TEST_LOG"), command + "\n");
        foreach (string arg in args) {
            if (arg.EndsWith(".sh") && File.Exists(arg))
                File.Copy(arg, Environment.GetEnvironmentVariable("VPS_TEST_UPLOAD"), true);
        }
        if (command.Contains("PreferredAuthentications=none")) {
            string helper = Environment.GetEnvironmentVariable("SSH_ASKPASS");
            var start = new ProcessStartInfo(helper, "Password:");
            start.UseShellExecute = false;
            start.RedirectStandardOutput = true;
            using (var child = Process.Start(start)) {
                string output = child.StandardOutput.ReadToEnd();
                child.WaitForExit();
                if (child.ExitCode == 1 && output.Length == 0)
                    File.AppendAllText(Environment.GetEnvironmentVariable("VPS_TEST_LOG"), "PASSWORD_PROMPT_REJECTED\n");
            }
            Console.Error.WriteLine("Permission denied");
            return 255;
        }
        if (Environment.GetEnvironmentVariable("VPS_TEST_FAIL") == "harden" && command.Contains("'harden'")) return 42;
        if (Environment.GetEnvironmentVariable("VPS_TEST_FAIL") == "update-packages" && command.Contains("'update-packages'")) return 42;
        if (Environment.GetEnvironmentVariable("VPS_TEST_FAIL") == "admin-key" && command.Contains("BatchMode=yes")) {
            Console.WriteLine("SSH session output");
            return 255;
        }
        if (command.Contains("'status'")) return Environment.GetEnvironmentVariable("VPS_TEST_STATUS") == "complete" ? 13 : 10;
        return 0;
    }
}
''', encoding="utf-8")
            exe = root / "fake.exe"
            compile_command = "Add-Type -TypeDefinition (Get-Content -Raw -LiteralPath $env:VPS_TEST_CS) -OutputAssembly $env:VPS_TEST_EXE -OutputType ConsoleApplication"
            env = os.environ.copy()
            env.update(VPS_TEST_CS=str(cs), VPS_TEST_EXE=str(exe), VPS_TEST_LOG=str(root / "calls"),
                       VPS_TEST_UPLOAD=str(root / "uploaded.sh"))
            subprocess.run([POWERSHELL, "-NoProfile", "-Command", compile_command],
                           check=True, env=env, capture_output=True)
            source = (ROOT / "setup-vps.ps1").read_text(encoding="utf-8-sig")
            source = source.replace("(Get-Command ssh -ErrorAction Stop).Source", "'" + str(exe) + "'")
            source = source.replace("(Get-Command scp -ErrorAction Stop).Source", "'" + str(exe) + "'")
            script = root / "setup-vps.ps1"
            script.write_bytes(b"\xef\xbb\xbf" + source.encode("utf-8"))
            server_script = (ROOT / "vps-setup-server.sh").read_bytes().replace(b"\r\n", b"\n")
            (root / "vps-setup-server.sh").write_bytes(server_script.replace(b"\n", b"\r\n"))
            answers = "example.com\n22\nroot\nyes\nalice\nssh-ed25519 AAAA\nyes\nssh-ed25519 BBBB\nno\n8080\n"
            result = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                    input=answers, env=env, capture_output=True, text=True,
                                    encoding="utf-8", errors="replace", timeout=45)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((root / "uploaded.sh").read_bytes(), server_script)
            calls = (root / "calls").read_text(encoding="utf-8")
            self.assertIn("PreferredAuthentications=none", calls)
            self.assertIn("PasswordAuthentication=no", calls)
            self.assertIn("PASSWORD_PROMPT_REJECTED", calls)
            self.assertIn("StrictHostKeyChecking=yes", calls)
            for target in ("root@example.com:", "'status'", "'harden'"):
                call = next(line for line in calls.splitlines() if target in line)
                self.assertIn("BatchMode=no", call.split())
                self.assertIn("PreferredAuthentications=publickey,keyboard-interactive,password", call.split())
            admin_checks = [line for line in calls.splitlines() if "BatchMode=yes" in line]
            self.assertGreaterEqual(len(admin_checks), 2)
            for call in admin_checks:
                self.assertIn("PreferredAuthentications=publickey", call.split())
                self.assertIn("-l alice example.com", call)
            for target in ("alice@example.com:", "'finish'"):
                call = next(line for line in calls.splitlines() if target in line)
                self.assertIn("PreferredAuthentications=publickey", call.split())
            self.assertLess(calls.index("'update-packages'"), calls.index("'prepare' 'alice'"))
            self.assertIn(base64.b64encode(b"ssh-ed25519 AAAA").decode("ascii"), calls)
            self.assertIn(base64.b64encode(b"ssh-ed25519 BBBB").decode("ascii"), calls)
            self.assertIn("'harden' '22' 'alice' '8080'", calls)
            self.assertIn("-l alice example.com", calls)
            self.assertIn("'finish' 'alice'", calls)

            env["VPS_TEST_FAIL"] = "harden"
            failed = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                    input=answers.encode("ascii"), env=env, capture_output=True, timeout=45)
            self.assertNotEqual(failed.returncode, 0)
            self.assertTrue(any("Итог: не завершено".encode(encoding) in failed.stdout
                                for encoding in ("utf-8", "cp866", "cp1251")))
            self.assertIn(b"alice", failed.stdout)

            env.pop("VPS_TEST_FAIL")
            env["VPS_TEST_STATUS"] = "complete"
            existing_answers = "example.com\n22\nalice\n2\nbob\nssh-ed25519 CCCC\n"
            added_key = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                       input=existing_answers, env=env, capture_output=True, text=True,
                                       encoding="utf-8", errors="replace", timeout=45)
            self.assertEqual(added_key.returncode, 0, added_key.stdout + added_key.stderr)
            calls = (root / "calls").read_text(encoding="utf-8")
            add_key = next(line for line in calls.splitlines() if "'add-key' 'bob'" in line)
            self.assertIn("PreferredAuthentications=publickey", add_key.split())
            self.assertNotIn("'add-user' 'bob'", calls)

            new_user_answers = "example.com\n22\nalice\n1\ncarol\nssh-ed25519 DDDD\nno\n"
            added_user = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                        input=new_user_answers, env=env, capture_output=True, text=True,
                                        encoding="utf-8", errors="replace", timeout=45)
            self.assertEqual(added_user.returncode, 0, added_user.stdout + added_user.stderr)
            calls = (root / "calls").read_text(encoding="utf-8")
            self.assertIn("'add-user' 'carol'", calls)

            env.pop("VPS_TEST_STATUS")
            (root / "calls").write_text("", encoding="utf-8")
            cancelled = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                       input="example.com\n22\nroot\nno\n", env=env, capture_output=True,
                                       text=True, encoding="utf-8", errors="replace", timeout=45)
            self.assertNotEqual(cancelled.returncode, 0)
            self.assertNotIn("'update-packages'", (root / "calls").read_text(encoding="utf-8"))

            env["VPS_TEST_FAIL"] = "update-packages"
            (root / "calls").write_text("", encoding="utf-8")
            update_failed = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                           input=b"example.com\n22\nroot\nyes\n", env=env, capture_output=True, timeout=45)
            self.assertNotEqual(update_failed.returncode, 0)
            calls = (root / "calls").read_text(encoding="utf-8")
            self.assertIn("'update-packages'", calls)
            self.assertNotIn("'prepare'", calls)
            self.assertFalse(any("Имя администратора VPS:".encode(encoding) in update_failed.stdout
                                 for encoding in ("utf-8", "cp866", "cp1251")))

            env["VPS_TEST_FAIL"] = "admin-key"
            (root / "calls").write_text("", encoding="utf-8")
            admin_failed = subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)],
                                          input=answers, env=env, capture_output=True, text=True,
                                          encoding="utf-8", errors="replace", timeout=45)
            self.assertNotEqual(admin_failed.returncode, 0)
            self.assertNotIn("'harden'", (root / "calls").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
