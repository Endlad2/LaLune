"""Local Linux telemetry and tightly scoped administration for LaLune Panel."""

import json
import logging
import os
from collections import deque
from pathlib import Path
import shutil
import subprocess
import threading
import time

import psutil


class HostInfo:
    def __init__(self, data_dir):
        self.data_dir = Path(data_dir)
        self.process = psutil.Process()
        self.process.cpu_percent()
        self.previous_cpu = _cpu_sample()
        self.lock = threading.Lock()
        self.previous = None
        self.messages = deque(maxlen=500)
        self.core_job = None
        self.admin = os.getenv("PANEL_HOST_CONTROL") == "1"

    def metrics(self):
        with self.lock:
            memory = psutil.virtual_memory()
            swap = psutil.swap_memory()
            idle, total = _cpu_sample()
            previous_idle, previous_total = self.previous_cpu
            self.previous_cpu = idle, total
            cpu_interval = total - previous_total
            cpu = (max(0.0, min(100.0, 100 * (1 - (idle - previous_idle) / cpu_interval)))
                   if cpu_interval > 0 else None)
            disk = shutil.disk_usage(self.data_dir)
            interface = _default_interface()
            counters = psutil.net_io_counters(pernic=True).get(interface)
            rx = counters.bytes_recv if counters else None
            tx = counters.bytes_sent if counters else None
            now = time.monotonic()
            rx_rate = tx_rate = None
            if counters and self.previous is not None:
                before, old_interface, old_rx, old_tx = self.previous
                if interface == old_interface and now > before and rx >= old_rx and tx >= old_tx:
                    rx_rate, tx_rate = (rx - old_rx) / (now - before), (tx - old_tx) / (now - before)
            self.previous = (now, interface, rx, tx) if counters else None
            return {
                "scope": "host" if self.admin else "environment",
                "cpu": cpu,
                "process_cpu": self.process.cpu_percent(),
                "process_memory": self.process.memory_info().rss,
                "memory": {"total": memory.total, "used": memory.total - memory.available},
                "disk": {"total": disk.total, "used": disk.used},
                "swap": {"total": swap.total, "used": swap.used},
                "network": {"interface": interface, "rx": rx, "tx": tx,
                            "rx_rate": rx_rate, "tx_rate": tx_rate},
                "can_create_swap": self.admin and swap.total == 0,
                "can_install": self.admin,
            }

    def log(self, message):
        with self.lock:
            self.messages.append(time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime()) + " " + message)
        logging.info("%s", message)

    def logs(self):
        if self.admin:
            try:
                return self.action("logs")["text"]
            except (KeyError, ValueError, OSError, subprocess.SubprocessError):
                pass
        with self.lock:
            return "\n".join(self.messages)

    def core_status(self):
        with self.lock:
            if self.core_job is None:
                return {"state": "idle", "items": []}
            return {**self.core_job, "items": [dict(item) for item in self.core_job["items"]]}

    def start_cores(self, protocols, host, configure=None):
        if not self.admin:
            raise ValueError("Требуется установка панели на Linux через systemd")
        with self.lock:
            if self.core_job and self.core_job["state"] == "running":
                raise ValueError("Установка ядер уже запущена")
            items = [{"protocol": protocol, "state": "queued"} for protocol in protocols]
            self.core_job = {"state": "running", "items": items}
        threading.Thread(target=self._install_cores, args=(items, host, configure), daemon=True).start()

    def _install_cores(self, items, host, configure=None):
        for item in items:
            protocol = item["protocol"]
            with self.lock:
                item["state"] = "running"
            self.log(f"Установка ядра {protocol}")
            try:
                result = self.action("install", protocol.lower(), host)
            except (ValueError, OSError, subprocess.SubprocessError) as error:
                with self.lock:
                    item.update(state="error", error=str(error))
                self.log(f"Не удалось установить {protocol}")
            else:
                detected = result.pop("management", None)
                if configure is not None:
                    try:
                        configure(protocol, detected)
                    except Exception:
                        result["configuration_error"] = "Ядро запущено, но API управления не подтвердил настройки"
                        self.log(f"Не удалось подключить API управления {protocol}")
                    else:
                        result["configured"] = True
                with self.lock:
                    item.update(state="done", result=result)
                self.log(f"Ядро {protocol} запущено")
        with self.lock:
            self.core_job["state"] = "done"

    def action(self, *args):
        if not self.admin:
            raise ValueError("Требуется установка панели на Linux через systemd")
        result = subprocess.run(
            ["/usr/bin/sudo", "-n", "/usr/local/libexec/lalune-panel-host", *args],
            capture_output=True, text=True, timeout=900, check=False,
        )
        if result.returncode:
            raise ValueError(result.stderr.strip()[-300:] or "Системная операция завершилась ошибкой")
        return json.loads(result.stdout)


def _default_interface():
    try:
        for row in Path("/proc/net/route").read_text().splitlines()[1:]:
            fields = row.split()
            if len(fields) > 3 and fields[1] == "00000000" and int(fields[3], 16) & 1:
                return fields[0]
    except (OSError, ValueError):
        pass
    return None


def _cpu_sample():
    times = psutil.cpu_times()._asdict()
    total = sum(value for key, value in times.items() if key not in ("guest", "guest_nice"))
    idle = times.get("idle", 0.0) + times.get("iowait", 0.0)
    return idle, total
