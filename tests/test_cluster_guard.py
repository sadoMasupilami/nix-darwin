"""Tests config/cluster-guard/cluster-guard.zsh in a real interactive zsh.

kubectl and talosctl answer `config` with the real programs from PATH; every
other call only lands in a log, so nothing ever talks to a cluster.
"""

from __future__ import annotations

import os
from pathlib import Path
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

GUARD = Path(__file__).resolve().parents[1] / "config/cluster-guard/cluster-guard.zsh"
QUESTION = "Run it? [y/N] "
TIMEOUT = 20.0

KUBECONFIG = """\
apiVersion: v1
kind: Config
current-context: acme-prod
clusters:
- {name: c, cluster: {server: "https://127.0.0.1:1"}}
contexts:
- {name: acme-prod, context: {cluster: c, user: u, namespace: shop}}
- {name: acme-test, context: {cluster: c, user: u}}
users:
- {name: u, user: {}}
"""

TALOSCONFIG = """\
context: talos-prod
contexts:
  talos-prod: {endpoints: [127.0.0.1]}
  talos-test: {endpoints: [127.0.0.1]}
"""

PATTERNS = """\
# Upper case on purpose: matching ignores case.
kube *-PROD
talos talos-prod
workspace live
dir ~/infra/*/prod
"""

ZSHRC = """\
PS1='ready> ' PS2= RPS1=
unsetopt zle prompt_cr prompt_sp
alias k=kubectl h=helm t=terraform
[[ -r ~/.config/cluster-guard/production.conf ]] && source {guard}
"""

STUB = """\
#!/bin/sh
[ "$1" = config ] && exec {real} "$@"
[ -t 0 ] || cat >/dev/null
echo "{name} $*" >>"$HOME/log"
"""


class GuardCase(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.log = self.home / "log"
        self.write(".kube/config", KUBECONFIG)
        self.write(".talos/config", TALOSCONFIG)
        self.write(".config/cluster-guard/production.conf", PATTERNS)
        self.write(".zshrc", ZSHRC.format(guard=shlex.quote(str(GUARD))))
        self.write("infra/acme/dev/.terraform/environment", "live")
        (self.home / "infra/acme/prod/network").mkdir(parents=True)
        for name in ("kubectl", "helm", "terraform", "terragrunt", "talosctl"):
            real = shutil.which(name) if name in ("kubectl", "talosctl") else "false"
            self.assertIsNotNone(real, f"{name} is missing")
            self.write(f"bin/{name}", STUB.format(name=name, real=real))
            (self.home / "bin" / name).chmod(0o755)
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.home}/bin:{os.environ['PATH']}",
            "TERM": "xterm",
        }

    def write(self, name: str, text: str) -> None:
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def ran(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []


class RuleTests(GuardCase):
    def check(self, command: str, cwd: str = ".") -> str | None:
        """Return the printed target, or None if the command needs no question."""
        script = f"source {shlex.quote(str(GUARD))}; cluster_guard_check {command}"
        result = subprocess.run(
            ["zsh", "-f", "-c", script],
            cwd=self.home / cwd,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=TIMEOUT,
        )
        return result.stdout if result.returncode == 0 else None

    def assert_asks(self, command: str, target: str = "", cwd: str = ".") -> None:
        found = self.check(command, cwd)
        self.assertIsNotNone(found, f"no question for: {command}")
        self.assertIn(target, found or "", command)

    def assert_runs(self, *commands: str, cwd: str = ".") -> None:
        for command in commands:
            self.assertIsNone(self.check(command, cwd), f"question for: {command}")

    def test_kubectl(self) -> None:
        shop = "Context: acme-prod\nNamespace: shop"
        self.assert_asks("kubectl delete pod x", shop)
        self.assert_asks("kubectl apply -f -", shop)
        self.assert_asks("kubectl rollout restart deploy/x", shop)
        self.assert_asks("kubectl delete pod x --dry-run=none", shop)
        self.assert_asks("kubectl unknown-plugin", shop)
        self.assert_asks("kubectl -n web delete pod x", "Namespace: web")
        self.assert_asks("kubectl delete pod x --namespace=web", "Namespace: web")
        self.assert_asks("kubectl delete pod -A --all", "Namespace: all namespaces")
        self.assert_asks(
            "kubectl exec -itn web x -- sh --help --context acme-test", "Namespace: web"
        )
        self.assert_runs(
            "kubectl",
            "kubectl get pods",
            "kubectl -n web logs -f x",
            "kubectl rollout status deploy/x",
            "kubectl config use-context acme-test",
            "kubectl delete pod x --dry-run=server",
            "kubectl delete --help",
            "kubectl __complete delete pod ''",
            "kubectl --context acme-test delete pod x",
            "kubectl delete pod x --context=acme-test",
        )

    def test_helm(self) -> None:
        self.assert_asks("helm -n web upgrade a b", "Context: acme-prod\nNamespace: web")
        self.assert_asks("helm uninstall a", "Namespace: shop")
        self.assert_runs(
            "helm list -A",
            "helm diff upgrade a b",
            "helm upgrade a b --dry-run",
            "helm upgrade a b --kube-context acme-test",
        )

    def test_talosctl(self) -> None:
        self.assert_asks("talosctl -n 10.0.0.1 reset", "Talos context: talos-prod\nNodes: 10.0.0.1")
        self.assert_asks("talosctl service kubelet restart")
        self.assert_asks("talosctl etcd alarm disarm")
        self.assert_runs(
            "talosctl get members",
            "talosctl service kubelet",
            "talosctl etcd alarm list",
            "talosctl apply-config -f x --dry-run",
            "talosctl --context talos-test reboot",
        )

    def test_terraform_and_terragrunt(self) -> None:
        self.assert_asks("terraform apply", "Kubernetes context: acme-prod")
        self.assert_asks("terragrunt run --all -- apply", "Kubernetes context: acme-prod")
        self.env["KUBECONFIG"] = "/nonexistent"
        self.assert_runs("terraform apply", "terragrunt run --all -- apply")
        self.assert_asks("terraform -chdir=infra/acme/dev apply", "Workspace: live")
        self.assert_asks("terraform state rm x", "Workspace: live", cwd="infra/acme/dev")
        self.assert_asks("terraform destroy", "prod/network", cwd="infra/acme/prod/network")
        self.assert_asks("terragrunt --working-dir infra/acme/prod apply", "Directory: ")
        self.assert_runs(
            "terraform",
            "terraform plan -out=x",
            "terraform state list",
            "terraform apply -help",
            "terragrunt run --all plan",
            "terragrunt state list",
            cwd="infra/acme/prod",
        )

    def test_prompt_classes(self) -> None:
        script = f"""
            POWERLEVEL9K_KUBECONTEXT_CLASSES=('*' DEFAULT)
            POWERLEVEL9K_TERRAFORM_CLASSES=('*' OTHER)
            POWERLEVEL9K_KUBECONTEXT_SHOW_ON_COMMAND='kubectl|helm'
            source {shlex.quote(str(GUARD))}
            print -rl -- $POWERLEVEL9K_KUBECONTEXT_CLASSES $POWERLEVEL9K_TERRAFORM_CLASSES
            print -r -- $POWERLEVEL9K_KUBECONTEXT_SHOW_ON_COMMAND
            print -r -- $POWERLEVEL9K_KUBECONTEXT_PRODUCTION_BACKGROUND
        """
        result = subprocess.run(
            ["zsh", "-f", "-c", script], env=self.env, capture_output=True, text=True, timeout=TIMEOUT
        )
        self.assertEqual(result.stderr, "")
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "(#i)*-PROD",
                "PRODUCTION",
                "(#i)*-PROD/*",
                "PRODUCTION",
                "*",
                "DEFAULT",
                "(#i)live",
                "PRODUCTION",
                "*",
                "OTHER",
                "kubectl|helm|terraform|terragrunt",
                "1",
            ],
        )

    def test_no_pattern_file(self) -> None:
        (self.home / ".config/cluster-guard/production.conf").unlink()
        self.assert_runs("kubectl delete pod x", "terraform apply", "talosctl reset")


class TerminalTests(GuardCase):
    def setUp(self) -> None:
        super().setUp()
        self.output = ""
        self.shell()

    def shell(self) -> None:
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.home)
            os.execvpe("zsh", ["zsh", "-d", "-i"], self.env)

        self.fd = fd

        def stop() -> None:
            os.close(fd)
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)

        self.addCleanup(stop)
        self.read_until("ready> ")

    def read_until(self, text: str) -> str:
        """Return the output up to text, which must arrive in time."""
        deadline = time.monotonic() + TIMEOUT
        while text not in self.output:
            ready, _, _ = select.select([self.fd], [], [], deadline - time.monotonic())
            if not ready:
                self.fail(f"timed out waiting for {text!r}, got {self.output!r}")
            self.output += re.sub(r"\x1b\[[\d;]*m", "", os.read(self.fd, 4096).decode())
        found, self.output = self.output.split(text, 1)
        return found

    def send(self, line: str) -> None:
        os.write(self.fd, line.encode())

    def run_line(self, line: str, answer: str | None = None) -> str:
        """Run a line, answer the expected question, return all output."""
        self.send(line + "\n")
        before = ""
        if answer is not None:
            before = self.read_until(QUESTION)
            self.send(answer)
        output = before + self.read_until("ready> ")
        if answer is None:
            self.assertNotIn(QUESTION, output)
        return output

    def test_only_yes_runs_the_command(self) -> None:
        output = self.run_line("k delete pod 100%", "\n")
        self.assertIn("Production: kubectl delete pod 100%", output)
        self.assertIn("\r\n  Context: acme-prod\r\n  Namespace: shop\r\n", output)
        self.run_line("h uninstall a", "n\n")
        self.assertEqual(self.ran(), [])
        self.run_line("t apply", "y\n")
        self.run_line("k delete pod 'a b'", "yes\n")
        self.assertEqual(self.ran(), ["terraform apply", "kubectl delete pod a b"])

    def test_refusal_stops_a_command_list(self) -> None:
        self.run_line("k delete pod x && k delete pod y", "n\n")
        self.assertIn("rc=1", self.run_line("k delete pod x || echo rc=$?", "n\n"))
        self.assertEqual(self.ran(), [])

    def test_ctrl_c_does_not_run_the_command(self) -> None:
        self.run_line("k delete pod x", "\x03")
        self.assertEqual(self.ran(), [])

    def test_reading_never_asks(self) -> None:
        self.run_line("k get pods; h list; t plan; talosctl get members")
        self.assertEqual(len(self.ran()), 4)

    def test_pipes(self) -> None:
        self.run_line("echo manifest | k apply -f -", "y\n")
        self.run_line("k delete pod x | cat", "y\n")
        self.run_line("echo manifest | k apply -f - | cat", "y\n")
        self.run_line("out=$(k delete pod y)", "y\n")
        self.assertEqual(
            self.ran(),
            [
                "kubectl apply -f -",
                "kubectl delete pod x",
                "kubectl apply -f -",
                "kubectl delete pod y",
            ],
        )

    def test_context_change_counts_at_once(self) -> None:
        self.run_line("command kubectl config use-context acme-test")
        self.run_line("k delete pod x")
        self.assertEqual(self.ran(), ["kubectl delete pod x"])

    def test_sh_emulation(self) -> None:
        # bashcompinit completes terraform by calling it this way.
        self.run_line("() { emulate -L sh; terraform workspace; }")
        self.assertEqual(self.ran(), ["terraform workspace"])

    def test_bypass(self) -> None:
        self.run_line("command kubectl delete pod x")
        self.assertEqual(self.ran(), ["kubectl delete pod x"])

    def test_scripts_never_ask(self) -> None:
        self.write("script", "kubectl delete pod x\n")
        self.run_line("zsh script")
        # Tools such as editors run commands with a sourced zshrc but without
        # an interactive shell.
        self.run_line("zsh -c 'source ~/.zshrc; kubectl delete pod y' </dev/null")
        self.assertEqual(self.ran(), ["kubectl delete pod x", "kubectl delete pod y"])

    def test_no_pattern_file_changes_nothing(self) -> None:
        (self.home / ".config/cluster-guard/production.conf").unlink()
        self.shell()
        self.assertIn("rc=1", self.run_line("typeset -f kubectl cluster_guard_check; echo rc=$?"))
        self.run_line("k delete pod x")
        self.assertEqual(self.ran(), ["kubectl delete pod x"])


if __name__ == "__main__":
    unittest.main()
