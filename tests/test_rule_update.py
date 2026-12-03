"""Exercise host orchestration and interruptions without contacting Docker or DNS."""

import importlib.machinery
import importlib.util
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock, call, patch

loader = importlib.machinery.SourceFileLoader(
    "rule_updater", str(Path(__file__).resolve().parents[1] / "scripts/mail-sentinel-update-rules")
)
spec = importlib.util.spec_from_loader(loader.name, loader)
updater = importlib.util.module_from_spec(spec)
loader.exec_module(updater)

OLD = ("4.000001", "old", "site", "boot1")
NEW = ("4.000001", "new", "site", "boot2")
HEALTHY = {"Status": "running", "Health": {"Status": "healthy"}}


class RuleUpdateTest(unittest.TestCase):
    def setUp(self):
        self.service = updater.Service.__new__(updater.Service)
        self.service.container = "container"
        self.service.policy = "unless-stopped"
        self.service.clean_helper = Mock()
        self.rules = self.service.rules = Mock()
        self.boot = self.service.boot = Mock(return_value=(HEALTHY, OLD))
        self.sleep = patch.object(updater.time, "sleep").start()
        self.docker = patch.object(updater, "docker").start()
        self.addCleanup(patch.stopall)

    def test_unchanged_does_not_restart_or_mark(self):
        self.rules.side_effect = [["idle", "old"], ["image", "4.000001", "site"], ["unchanged"]]
        self.service.update("update")
        self.assertEqual(self.rules.call_args_list, [
            call("status"), call("identity"), call("prepare", "old", "site", "boot1")
        ])
        self.docker.assert_not_called()

    def test_failed_prepare_does_not_restart(self):
        for status in (2, 3, 4):
            with self.subTest(status=status):
                self.rules.side_effect = [
                    ["idle", "old"], ["image", "4.000001", "site"],
                    subprocess.CalledProcessError(status, "prepare"),
                ]
                with self.assertRaises(subprocess.CalledProcessError):
                    self.service.update("update")
                self.docker.assert_not_called()

    def test_incompatible_site_or_version_refuses_update(self):
        for identity in (["image", "4.000002", "site"], ["image", "4.000001", "other"]):
            with self.subTest(identity=identity):
                self.rules.reset_mock()
                self.rules.side_effect = [["idle", "old"], identity]
                with self.assertRaisesRegex(updater.UpdateError, "version or site"):
                    self.service.update("update")
                self.assertEqual(self.rules.call_args_list, [call("status"), call("identity")])

    def test_helper_uses_running_image_and_mounts_only_rules(self):
        info = {
            "Id": "a" * 64,
            "Image": "sha256:running-image",
            "Config": {"User": "10001:10001"},
            "HostConfig": {"NetworkMode": "local-net", "RestartPolicy": {"Name": "unless-stopped"}},
            "Mounts": [
                {"Type": "volume", "Name": "rules", "Destination": updater.RULES, "RW": True},
                {"Type": "volume", "Name": "bayes", "Destination": "/var/lib/mail-sentinel", "RW": True},
            ],
        }
        self.docker.side_effect = [json.dumps([info]), "unchanged", ""]
        service = updater.Service("container")
        self.assertEqual(service.rules("prepare", "old", "site", "boot1"), ["unchanged"])
        invocation = self.docker.call_args_list[1]
        self.assertIn("sha256:running-image", invocation.args)
        self.assertIn("type=volume,src=rules,dst=/var/lib/spamassassin,volume-nocopy", invocation.args)
        self.assertEqual(invocation.args.count("--mount"), 1)
        self.assertEqual(invocation.kwargs["timeout"], 900)

    def test_discard_unpublished_transaction(self):
        self.rules.side_effect = [["prepared", "old"], []]
        self.service.update("recover")
        self.assertEqual(self.rules.call_args_list, [call("status"), call("discard")])
        self.docker.assert_not_called()

    def test_interrupted_after_exchange_recovers_before_fetching(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], []]
        self.boot.side_effect = [(HEALTHY, OLD), ({"Status": "restarting"}, None), (HEALTHY, NEW)]
        self.service.update("update")
        self.docker.assert_called_once_with(
            "exec", "container", updater.SCRIPT, "restart-running", "boot1", "TERM", check=False
        )
        self.assertEqual(self.rules.call_args_list, [call("status"), call("commit", "new")])

    def test_interrupted_after_restart_does_not_restart_twice(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], []]
        self.boot.return_value = (HEALTHY, NEW)
        self.service.update("update")
        self.docker.assert_not_called()
        self.rules.assert_called_with("commit", "new")

    def test_commit_error_leaves_transaction_for_next_run(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], OSError("write failed")]
        self.boot.return_value = (HEALTHY, NEW)
        with self.assertRaises(OSError):
            self.service.update("update")
        self.assertEqual(self.rules.call_args_list, [call("status"), call("commit", "new")])

    def test_health_failure_rolls_back_and_restarts_old_rules(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], ["rollback", "old"], []]
        self.boot.side_effect = [
            ({"Status": "running", "Health": {"Status": "unhealthy"}}, NEW),
            (HEALTHY, NEW), (HEALTHY, ("4.000001", "old", "site", "boot3")),
        ]
        with self.assertRaisesRegex(updater.UpdateError, "restored previous rules"):
            self.service.update("update")
        self.assertEqual(self.rules.call_args_list, [
            call("status"), call("rollback"), call("finish-rollback", "old")
        ])
        self.docker.assert_called_once_with(
            "exec", "container", updater.SCRIPT, "restart-running", "boot2", "TERM", check=False
        )

    def test_restart_timeout_rolls_back(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], ["rollback", "old"], []]
        with patch.object(updater.time, "monotonic", side_effect=[0, 1, 2, 32, 33, 152, 153, 154]):
            with self.assertRaisesRegex(updater.UpdateError, "restored previous rules"):
                self.service.update("update")
        self.assertEqual([item.args[-1] for item in self.docker.call_args_list], ["TERM", "KILL"])
        self.rules.assert_called_with("finish-rollback", "old")

    def test_stopped_service_is_never_started(self):
        self.rules.side_effect = [["published", "new", "boot1", "site"], ["rollback", "old"], []]
        self.boot.return_value = ({"Status": "exited"}, None)
        with self.assertRaisesRegex(updater.UpdateError, "restored previous rules"):
            self.service.update("update")
        self.docker.assert_not_called()
        self.rules.assert_called_with("finish-rollback", "old")

    def test_resume_interrupted_rollback(self):
        self.rules.side_effect = [["rollback", "old"], ["rollback", "old"], []]
        self.service.update("update")
        self.docker.assert_not_called()
        self.rules.assert_called_with("finish-rollback", "old")


if __name__ == "__main__":
    unittest.main()
