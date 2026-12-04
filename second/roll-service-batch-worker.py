#!/usr/bin/env python3
"""Drain a service-batch worker before replacing it on the deployment host."""

import argparse
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path
from urllib.error import URLError
from urllib.parse import quote
from urllib.request import ProxyHandler, Request, build_opener


WORKERS = ("service-batch-10180", "service-batch-10181")
ROUTING_TIMEOUT = 90
AUTH_ENV_FILE = Path.home() / ".config/jenkins-deploy/service-batch-routing.env"


def container(name):
    result = subprocess.run(
        ["docker", "inspect", "--type", "container", name], check=True,
        capture_output=True, text=True,
    )
    return json.loads(result.stdout)[0]


def internal_ip(details):
    return details["NetworkSettings"]["Networks"]["network_prod"]["IPAddress"]


def gateway_header():
    key = "SERVER_CLOUD_INTERNAL_HEADER"
    if value := os.environ.get(key):
        return value
    if AUTH_ENV_FILE.is_file():
        for line in AUTH_ENV_FILE.read_text().splitlines():
            name, _, value = line.partition("=")
            if name.strip() == key and value.strip():
                return value.strip()
    raise RuntimeError(f"{key} is missing from the deployment environment")


class Routing:
    def __init__(self):
        self.eureka = f"http://{internal_ip(container('server-eureka-10210'))}:10210/eureka/apps/SERVICE-BATCH"
        self.gateway = f"http://{internal_ip(container('server-cloud-10200'))}:10200/server/cloud/health/batch"
        self.gateway_header = gateway_header()
        self.opener = build_opener(ProxyHandler({}))

    def request(self, url, method="GET", headers=None):
        request = Request(url, method=method, headers={"Accept": "application/json", **(headers or {})})
        # These calls target the private Docker network and must not use a host HTTP proxy.
        return self.opener.open(request, timeout=5)

    def registered_worker(self, details):
        with self.request(self.eureka) as response:
            registered = json.load(response)["application"]["instance"]
        hostname = details["Config"]["Hostname"]
        address = internal_ip(details)
        matches = [entry for entry in registered if entry["ipAddr"] == address
                   and entry["instanceId"].split(":", 1)[0] == hostname]
        return matches[0] if len(matches) == 1 else None

    def primary_worker_ids(self):
        with self.request(self.gateway, headers={"Auth-header": self.gateway_header}) as response:
            ids = json.load(response).get("healthyPrimaryWorkerIds")
        if not isinstance(ids, list) or not all(isinstance(worker, str) and worker for worker in ids):
            raise RuntimeError("The gateway health endpoint did not provide primary worker IDs")
        return set(ids)

    def set_status_override(self, worker_id, status, method):
        url = f"{self.eureka}/{quote(worker_id, safe='')}/status?value={status}"
        with self.request(url, method=method):
            pass


def wait_for(description, condition):
    deadline = time.monotonic() + ROUTING_TIMEOUT
    while time.monotonic() < deadline:
        try:
            result = condition()
            if result:
                return result
        except (URLError, TimeoutError):
            pass
        time.sleep(2)
    raise RuntimeError(f"Timed out waiting for {description}")


def is_healthy(details):
    state = details["State"]
    return state["Running"] and state.get("Health", {}).get("Status") == "healthy"


def confirmed_id(routing, details):
    record = routing.registered_worker(details) if is_healthy(details) else None
    return record["instanceId"] if record and record["status"] == "UP" else None


def check(routing, workers):
    worker_ids = [confirmed_id(routing, container(worker)) for worker in workers]
    if any(worker_id is None for worker_id in worker_ids) or not set(worker_ids) <= routing.primary_worker_ids():
        raise RuntimeError("Both worker containers must be healthy and confirmed in the gateway routing list")
    print("Verified both workers in the gateway routing list", flush=True)


def replace(routing, worker, peer, command):
    old_container = container(worker)
    peer_id = confirmed_id(routing, container(peer))
    if peer_id is None or peer_id not in routing.primary_worker_ids():
        raise RuntimeError(f"{peer} must be routable before replacing {worker}")
    old_record = routing.registered_worker(old_container)
    if old_record is None or old_record["status"] != "UP":
        raise RuntimeError(f"{worker} must have an active Eureka registration before the planned rollout")

    old_id = old_record["instanceId"]
    replaced = False
    try:
        routing.set_status_override(old_id, "OUT_OF_SERVICE", "PUT")

        def drained():
            candidates = routing.primary_worker_ids()
            return old_id not in candidates and peer_id in candidates

        wait_for(f"{worker} to drain while {peer} stays routable", drained)
        print(f"Drained {worker}; {peer} is still routable", flush=True)
        subprocess.run(command, check=True)
        replaced = True
    finally:
        if not replaced:
            try:
                current = container(worker)
                if current["Id"] == old_container["Id"] and is_healthy(current):
                    routing.set_status_override(old_id, "UP", "DELETE")
                    print(f"Restored {worker} after the aborted rollout", file=sys.stderr, flush=True)
            except (KeyError, OSError, subprocess.CalledProcessError) as error:
                print(f"Could not restore the Eureka override for {worker}: {error}", file=sys.stderr, flush=True)

    def replacement_routable():
        current = container(worker)
        if current["Id"] == old_container["Id"]:
            return False
        new_id = confirmed_id(routing, current)
        return new_id is not None and {new_id, peer_id} <= routing.primary_worker_ids()

    wait_for(f"the replacement {worker} and {peer} to be routable", replacement_routable)
    print(f"{worker} replacement is routable", flush=True)


def interrupted(signum, _frame):
    raise InterruptedError(f"Worker rollout received signal {signum}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("check", "replace"))
    parser.add_argument("worker", choices=WORKERS)
    parser.add_argument("peer", choices=WORKERS)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.worker == args.peer:
        parser.error("worker and peer must be different")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if (args.action == "replace") != bool(command):
        parser.error("only replace takes a Docker Compose command")

    signal.signal(signal.SIGTERM, interrupted)
    try:
        routing = Routing()
        if args.action == "check":
            check(routing, (args.worker, args.peer))
        else:
            replace(routing, args.worker, args.peer, command)
    except (KeyError, OSError, RuntimeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Batch worker rollout failed: {error}\n")


if __name__ == "__main__":
    main()
