import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location("worker_rollout", Path(__file__).with_name("roll-service-batch-worker.py"))
rollout = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rollout)


def healthy(container_id, instance_id):
    return {"Id": container_id, "instanceId": instance_id, "State": {"Running": True, "Health": {"Status": "healthy"}}}


class WorkerRolloutTest(unittest.TestCase):
    first, second = rollout.WORKERS
    command = ("docker", "compose", "up")

    def setUp(self):
        self.routing = Mock()
        self.routing.registered_worker.side_effect = lambda details: {
            "instanceId": details["instanceId"], "status": "UP",
        }
        self.current = {
            self.first: healthy("old-container", "old"),
            self.second: healthy("peer-container", "peer"),
        }

    def test_replaces_after_drain_and_waits_for_the_new_worker_in_the_gateway(self):
        self.routing.primary_worker_ids.side_effect = [
            {"old", "peer"}, {"old", "peer"}, {"peer"}, {"peer"}, {"new", "peer"},
        ]

        def compose(*_, **__):
            self.routing.set_status_override.assert_called_once_with("old", "OUT_OF_SERVICE", "PUT")
            self.assertEqual(self.routing.primary_worker_ids.call_count, 3)
            self.current[self.first] = healthy("new-container", "new")

        with patch.object(rollout, "container", self.current.__getitem__), \
                patch.object(rollout.subprocess, "run", side_effect=compose) as run, \
                patch.object(rollout.time, "sleep"):
            rollout.replace(self.routing, self.first, self.second, self.command)

        run.assert_called_once_with(self.command, check=True)
        self.assertEqual(self.routing.primary_worker_ids.call_count, 5)
        self.assertEqual(self.routing.set_status_override.call_count, 1)

    def test_losing_the_peer_during_drain_prevents_replacement_and_restores_the_old_worker(self):
        self.routing.primary_worker_ids.side_effect = [{"old", "peer"}, set()]

        def timed_out(_description, predicate):
            self.assertFalse(predicate())
            raise RuntimeError("drain timeout")

        with patch.object(rollout, "container", self.current.__getitem__), \
                patch.object(rollout.subprocess, "run") as run, patch.object(rollout, "wait_for", timed_out):
            with self.assertRaisesRegex(RuntimeError, "drain timeout"):
                rollout.replace(self.routing, self.first, self.second, self.command)

        run.assert_not_called()
        self.assertEqual(self.routing.set_status_override.call_args_list,
                         [call("old", "OUT_OF_SERVICE", "PUT"), call("old", "UP", "DELETE")])

    def test_a_worker_whose_peer_is_unroutable_is_left_running(self):
        self.routing.primary_worker_ids.return_value = {"old"}

        with patch.object(rollout, "container", self.current.__getitem__), patch.object(rollout.subprocess, "run") as run:
            with self.assertRaisesRegex(RuntimeError, "must be routable"):
                rollout.replace(self.routing, self.first, self.second, self.command)

        run.assert_not_called()
        self.routing.set_status_override.assert_not_called()


if __name__ == "__main__":
    unittest.main()
