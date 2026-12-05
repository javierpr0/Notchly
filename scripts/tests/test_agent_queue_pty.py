"""Exercise the production process gate against real macOS PTYs."""
import base64
import os
from pathlib import Path
import select
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AgentQueuePTYTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory(prefix="notchly-agent-pty-")
        root = Path(cls.folder.name)
        main = root / "main.swift"
        main.write_text('''import Foundation
import Darwin
if CommandLine.arguments[1] == "packet" {
    let prompt = String(data: Data(base64Encoded: CommandLine.arguments[2])!, encoding: .utf8)!
    print(Data(AgentPromptPolicy.packet(for: prompt)!.utf8).base64EncodedString())
} else if CommandLine.arguments[1] == "resolve" {
    let env = AgentLaunchEnvironment(variables: ["PATH": CommandLine.arguments[2]])
    print(try env.executable(named: CommandLine.arguments[3]))
} else if CommandLine.arguments[1] == "owner" {
    let pid = Int32(CommandLine.arguments[2])!
    let fd = Int32(CommandLine.arguments[3])!
    switch AgentProcessProbe.owner(pid: pid, descriptor: fd, running: true) {
    case .shell: print("shell")
    case .agent(let provider, _): print(provider.rawValue)
    case .other(let process): print(process.label)
    case .unknown: print("unknown")
    case .stopped: print("stopped")
    }
} else if CommandLine.arguments[1] == "activity" {
    let pid = Int32(CommandLine.arguments[2])!
    let fd = Int32(CommandLine.arguments[3])!
    switch AgentProcessProbe.activity(pid: pid, descriptor: fd, running: true) {
    case .stopped: print("stopped")
    case .idleShell: print("shell")
    case .unknown: print("unknown")
    case .running(let processes): print(processes.map { $0.label }.joined(separator: ","))
    }
} else {
    let pid = Int32(CommandLine.arguments[1])!
    let fd = Int32(CommandLine.arguments[2])!
    print(AgentProcessProbe.verified(pid: pid, descriptor: fd, executables: [CommandLine.arguments[3]]))
}
''')
        cls.probe = root / "probe"
        subprocess.run(["swiftc", str(ROOT / "Notchy/AgentQueuePolicy.swift"),
                        str(ROOT / "Notchy/AgentLaunchPolicy.swift"),
                        str(ROOT / "Notchy/BoundedFileIO.swift"),
                        str(ROOT / "Notchy/ShellSafety.swift"), str(ROOT / "Notchy/ProcessRunner.swift"),
                        str(main), "-o", str(cls.probe)], check=True, capture_output=True, timeout=60)

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def spawn(self, executable):
        pid, fd = os.forkpty()
        if pid == 0:
            os.execve(executable, [executable], {"PATH": "/usr/bin:/bin", "PS1": "❯ ", "TERM": "xterm-256color"})
        self.addCleanup(self.stop, pid, fd)
        return pid, fd

    @staticmethod
    def stop(pid, fd):
        os.close(fd)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass

    def verified(self, pid, fd, expected):
        result = subprocess.check_output([str(self.probe), str(pid), str(fd), expected],
                                         pass_fds=(fd,), text=True, timeout=3)
        return result.strip() == "true"

    def activity(self, pid, fd):
        return subprocess.check_output([str(self.probe), "activity", str(pid), str(fd)],
                                       pass_fds=(fd,), text=True, timeout=3).strip()

    def test_kernel_owner_recognizes_real_foreground_without_screen_text(self):
        pid, fd = self.native()
        value = subprocess.check_output([str(self.probe), "owner", str(pid), str(fd)],
                                        pass_fds=(fd,), text=True, timeout=3).strip()
        self.assertEqual(value, "cat")
        pid, fd = self.spawn("/bin/sh")
        select.select([fd], [], [], 2)
        value = subprocess.check_output([str(self.probe), "owner", str(pid), str(fd)],
                                        pass_fds=(fd,), text=True, timeout=3).strip()
        self.assertEqual(value, "shell")

    def test_native_provider_identity_uses_actual_executable_path(self):
        fixture = Path(self.folder.name) / "claude" / "versions" / "1.2.3"
        fixture.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", str(fixture)],
                       input="#include <unistd.h>\nint main(void) { char b; while (read(0, &b, 1) > 0) {} return 0; }",
                       text=True, check=True, capture_output=True, timeout=30)
        pid, fd = self.spawn(str(fixture))
        deadline = time.monotonic() + 2
        while True:
            value = subprocess.check_output([str(self.probe), "owner", str(pid), str(fd)],
                                            pass_fds=(fd,), text=True, timeout=3).strip()
            if value == "claude":
                break
            if time.monotonic() > deadline:
                self.fail(f"provider process was not recognized: {value}")
            time.sleep(0.02)

    def test_resolved_launch_path_matches_kernel_through_alias(self):
        folder = Path(self.folder.name) / "canonical-launch"
        folder.mkdir()
        fixture = folder / "claude"
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", str(fixture)],
                       input="#include <unistd.h>\nint main(void) { char b; while (read(0, &b, 1) > 0) {} return 0; }",
                       text=True, check=True, capture_output=True, timeout=30)
        alias = Path(self.folder.name) / "launch-alias"
        alias.symlink_to(folder, target_is_directory=True)
        expected = subprocess.check_output([str(self.probe), "resolve", str(alias), "claude"],
                                           text=True, timeout=3).strip()
        self.assertEqual(expected, str(fixture.resolve()))
        pid, fd = self.spawn(str(alias / "claude"))
        deadline = time.monotonic() + 2
        while not self.verified(pid, fd, expected):
            if time.monotonic() >= deadline:
                self.fail("resolved launch path did not match the foreground kernel path")
            time.sleep(0.02)

    def test_provider_identity_survives_child_taking_foreground(self):
        fixture = Path(self.folder.name) / "claude"
        source = r"""
#include <unistd.h>
#include <sys/wait.h>
#include <signal.h>
int main(void) {
    int ready[2];
    if (pipe(ready) != 0) return 1;
    pid_t child = fork();
    if (child < 0) return 2;
    if (child == 0) {
        close(ready[0]);
        if (setpgid(0, 0) != 0) _exit(3);
        write(ready[1], "x", 1);
        close(ready[1]);
        execl("/bin/cat", "cat", (char *)0);
        _exit(4);
    }
    close(ready[1]);
    char b;
    if (read(ready[0], &b, 1) != 1) return 5;
    close(ready[0]);
    if (tcsetpgrp(0, child) != 0) return 6;
    kill(child, SIGCONT);
    waitpid(child, 0, 0);
    return 0;
}
"""
        # Separate location from the versioned-path fixture.
        fixture = fixture / "native" / "claude"
        fixture.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", str(fixture)],
                       input=source, text=True, check=True, capture_output=True, timeout=30)
        pid, fd = self.spawn(str(fixture))
        deadline = time.monotonic() + 2
        while self.activity(pid, fd) != "cat":
            if time.monotonic() > deadline:
                self.fail("fixture child did not take foreground")
            time.sleep(0.02)
        value = subprocess.check_output([str(self.probe), "owner", str(pid), str(fd)],
                                        pass_fds=(fd,), text=True, timeout=3).strip()
        self.assertEqual(value, "claude")

    def test_all_provider_processes_are_distinguished_in_parallel_ptys(self):
        fixtures = Path(self.folder.name) / "provider-catalog"
        fixtures.mkdir()
        active = []
        for executable, expected in [
            ("claude", "claude"), ("codex", "codex"), ("opencode", "openCode"),
            ("hermes", "hermes"), ("gemini", "gemini"), ("kiro-cli", "kiro"), ("grok", "grok")
        ]:
            fixture = fixtures / executable
            subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", str(fixture)],
                           input="#include <unistd.h>\nint main(void) { char b; while (read(0, &b, 1) > 0) {} return 0; }",
                           text=True, check=True, capture_output=True, timeout=30)
            active.append((*self.spawn(str(fixture)), expected))
        for pid, fd, expected in active:
            deadline = time.monotonic() + 2
            while True:
                value = subprocess.check_output([str(self.probe), "owner", str(pid), str(fd)],
                                                pass_fds=(fd,), text=True, timeout=3).strip()
                if value == expected:
                    break
                if time.monotonic() > deadline:
                    self.fail(f"expected {expected}, got {value}")
                time.sleep(0.02)

    def test_activity_recognizes_native_foreground_process_and_shell(self):
        pid, fd = self.native()
        self.assertEqual(self.activity(pid, fd), "cat")
        pid, fd = self.spawn("/bin/sh")
        deadline = time.monotonic() + 2
        while self.activity(pid, fd) != "shell":
            if time.monotonic() > deadline:
                self.fail("idle shell was not recognized")
            time.sleep(0.02)

    def test_activity_recognizes_background_job_in_idle_shell(self):
        pid, fd = self.spawn("/bin/sh")
        select.select([fd], [], [], 2)
        os.write(fd, b"sleep 5 &\n")
        deadline = time.monotonic() + 2
        while "sleep" not in self.activity(pid, fd):
            if time.monotonic() > deadline:
                self.fail("background job was not recognized")
            time.sleep(0.02)

    def native(self):
        pid, fd = self.spawn("/bin/cat")
        deadline = time.monotonic() + 2
        while not self.verified(pid, fd, "/bin/cat"):
            if time.monotonic() >= deadline:
                self.fail("native foreground process was not verified")
            time.sleep(0.02)
        return pid, fd

    def test_shell_is_rejected_even_if_expected_path_and_prompt_are_spoofed(self):
        pid, fd = self.spawn("/bin/sh")
        select.select([fd], [], [], 2)
        self.assertFalse(self.verified(pid, fd, "/bin/sh"))
        self.assertFalse(self.verified(pid, fd, "/bin/cat"))

    def test_native_process_receives_literal_framed_prompt_without_shell_expansion(self):
        pid, fd = self.native()
        marker = Path(self.folder.name) / "command-must-not-execute"
        prompt = f"$(touch {marker})\nprintf multiline\nnext\tline\x1b[201~\r"
        packet = base64.b64decode(subprocess.check_output([
            str(self.probe), "packet", base64.b64encode(prompt.encode()).decode()], timeout=3))
        os.write(fd, packet)
        output = b""
        deadline = time.monotonic() + 2
        while b"touch" not in output and time.monotonic() < deadline:
            if select.select([fd], [], [], 0.1)[0]:
                output += os.read(fd, 8192)
        self.assertIn(b"touch", output)
        self.assertFalse(marker.exists())
        self.assertEqual(packet.count(b"\x1b[200~"), 1)
        self.assertEqual(packet.count(b"\x1b[201~"), 1)
        self.assertEqual(packet.count(b"\r"), 1)
        self.assertTrue(self.verified(pid, fd, "/bin/cat"))

    def test_agent_exit_cannot_leave_a_shell_for_a_late_prompt(self):
        pid, fd = self.native()
        os.kill(pid, signal.SIGTERM)
        os.waitpid(pid, 0)
        self.assertFalse(self.verified(pid, fd, "/bin/cat"))
        marker = Path(self.folder.name) / "late-prompt-must-not-execute"
        try:
            os.write(fd, f"touch {marker}\r".encode())
        except OSError:
            pass
        self.assertFalse(marker.exists())

    def test_wrong_process_identity_cannot_use_a_native_pty(self):
        pid, fd = self.native()
        self.assertFalse(self.verified(pid, fd, "/usr/bin/true"))
        self.assertFalse(self.verified(os.getpid(), fd, "/bin/cat"))


if __name__ == "__main__":
    unittest.main()
