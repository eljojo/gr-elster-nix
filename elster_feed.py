"""Feed one Elster meter's readings into Home Assistant.

Replays every elster-NNN.pcap in the data directory, then follows the newest
one as elster-rx appends to it. For the configured meter it:

  * publishes the cumulative register (kWh) to MQTT, with Home Assistant
    discovery, as a total_increasing energy sensor;
  * imports the hourly readings as an external statistic through Home
    Assistant's recorder/import_statistics websocket command, so each hour
    lands at the hour it was used rather than when the packet arrived
    (packets arrive 0.5-11.5 h after the hour, median 3.5 h).

Packet layouts follow apps/decode_pcap.py in argilo/gr-elster, except that a
malformed packet is skipped instead of ending the run: one truncated packet on
2026-02-12 stopped every later hourly decode.
"""

import argparse
import datetime
import glob
import json
import os
import re
import struct
import sys
import time

# The meter tags a few hourly slots with values like 41.9 and 83.0 kWh that are
# not usage (the register delta disagrees by ~750 kWh over 70 days if they are
# counted). 200 A x 240 V allows more than this, but this house peaks under 4.
MAX_KWH_PER_HOUR = 20.0
# Register sanity: it never goes down, and one update never jumps more than a
# week's use plus what MAX_KWH_PER_HOUR allows for the time since the last one.
# A flat cap froze the register for good once the captures had a gap: months
# without a reading put every later one past it.
MAX_REGISTER_STEP_KWH = 500


def bcd(raw):
    digits = raw.hex()
    return int(digits) if digits.isdigit() else None


class Meter:
    def __init__(self, lan_id):
        self.lan_id = lan_id
        self.hours = {}  # hour start (unix s) -> kWh used in that hour
        self.register = None
        self.register_at = None

    def packet(self, ts, pkt):
        """Take one captured packet; return True if it carried our meter's data."""
        if len(pkt) < 19:
            return False
        len1, _flag, src, _dst = struct.unpack(">BBII", pkt[0:10])
        if src != self.lan_id or src & 0x80000000:
            return False
        len4 = pkt[16]
        if len4 != len1 - 17:
            return False
        cmd = pkt[18]
        if cmd == 0xCE and len4 >= 10 and len(pkt) >= 27:
            cur_hour, last_hour, n = struct.unpack(">HHB", pkt[22:27])
            if len(pkt) < 27 + 2 * n:
                return False
            values = struct.unpack(">" + "H" * n, pkt[27:27 + 2 * n])
            # cur_hour is the meter's hour in progress when it transmitted.
            now_hour = int(ts) // 3600 * 3600
            first = last_hour - n + 1
            for i, raw in enumerate(values):
                kwh = raw / 100
                if kwh > MAX_KWH_PER_HOUR:
                    continue
                start = now_hour - ((cur_hour - (first + i)) % 65536) * 3600
                self.hours[start] = kwh
            return True
        if cmd == 0x23 and len4 == 0x2A and len(pkt) >= 28:
            reading = bcd(pkt[25:28])
            if reading is None:
                return False
            if self.register is not None:
                hours = max(0.0, (ts - self.register_at) / 3600)
                ceiling = self.register + MAX_REGISTER_STEP_KWH + hours * MAX_KWH_PER_HOUR
                if not self.register <= reading <= ceiling:
                    return False
            self.register, self.register_at = reading, ts
            return True
        return False


class Pcap:
    def __init__(self, path):
        self.f = open(path, "rb")
        magic = self.f.read(4)
        if magic == b"\xa1\xb2\xc3\xd4":
            self.endian = ">"
        elif magic == b"\xd4\xc3\xb2\xa1":
            self.endian = "<"
        else:
            raise ValueError(f"{path}: not a pcap file")
        self.f.read(20)

    def records(self):
        """Yield (timestamp, packet) for each complete record not yet read."""
        while True:
            pos = self.f.tell()
            hdr = self.f.read(16)
            if len(hdr) < 16:
                self.f.seek(pos)
                return
            sec, usec, caplen, _wirelen = struct.unpack(self.endian + "IIII", hdr)
            pkt = self.f.read(caplen)
            if len(pkt) < caplen:
                self.f.seek(pos)  # elster-rx is mid-write; take it next time
                return
            yield sec + usec / 1e6, pkt

    def close(self):
        self.f.close()


def pcaps(data_dir):
    """Captures oldest first, the one elster-rx is writing last.

    Ordered by when they were last written, not by number: elster-rx takes the
    lowest free number, so once old captures are pruned a new one is
    elster-001 again, and by number it would sort before ones written days ago.
    """
    files = glob.glob(os.path.join(data_dir, "elster-*.pcap"))
    return sorted(files, key=lambda p: (os.path.getmtime(p), int(re.search(r"(\d+)\.pcap$", p).group(1))))


class Mqtt:
    def __init__(self, args, lan_dec):
        import paho.mqtt.client as mqtt

        self.prefix = f"elster/{lan_dec}"
        self.client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"elster-feed-{lan_dec}")
        if args.mqtt_user:
            self.client.username_pw_set(args.mqtt_user, read_secret(args.mqtt_password_file))
        self.client.will_set(f"{self.prefix}/availability", "offline", retain=True)
        self.client.connect(args.mqtt_host, args.mqtt_port)
        self.client.loop_start()
        self.client.publish(
            f"homeassistant/sensor/elster_{lan_dec}/energy/config",
            json.dumps({
                "name": "Energy",
                "unique_id": f"elster_{lan_dec}_energy",
                "state_topic": f"{self.prefix}/energy",
                "json_attributes_topic": f"{self.prefix}/energy/attributes",
                "availability_topic": f"{self.prefix}/availability",
                "device_class": "energy",
                "state_class": "total_increasing",
                "unit_of_measurement": "kWh",
                "device": {
                    "identifiers": [f"elster_{lan_dec}"],
                    "name": f"Electricity meter {lan_dec}",
                    "manufacturer": "Elster",
                    "model": "REX2 (R1S)",
                },
            }),
            retain=True,
        )
        self.client.publish(f"{self.prefix}/availability", "online", retain=True)

    def register(self, kwh, at):
        stamp = datetime.datetime.fromtimestamp(at, datetime.timezone.utc).isoformat()
        self.client.publish(f"{self.prefix}/energy", str(kwh), retain=True)
        self.client.publish(f"{self.prefix}/energy/attributes", json.dumps({"read_at": stamp}), retain=True)


class HomeAssistant:
    def __init__(self, args, lan_dec):
        self.url = args.ha_url
        self.token_file = args.ha_token_file
        self.ws = None
        self._connect()
        self.metadata = {
            "has_sum": True,
            "mean_type": 0,  # StatisticMeanType.NONE
            "name": f"Electricity meter {lan_dec}",
            "source": "elster",
            "statistic_id": f"elster:meter_{lan_dec}",
            "unit_class": "energy",
            "unit_of_measurement": "kWh",
        }

    def _connect(self):
        import websocket

        if self.ws is not None:
            try:
                self.ws.close()
            except Exception:
                pass
        self.ws = websocket.create_connection(self.url, timeout=30)
        hello = json.loads(self.ws.recv())
        if hello.get("type") != "auth_required":
            raise RuntimeError(f"unexpected greeting: {hello}")
        self.ws.send(json.dumps({"type": "auth", "access_token": read_secret(self.token_file)}))
        if json.loads(self.ws.recv()).get("type") != "auth_ok":
            raise RuntimeError("Home Assistant rejected the token")
        self.next_id = 1

    def _request(self, message):
        """Send one command and return its reply, reconnecting once if the connection died.

        Between receive windows the connection sits idle for hours and gets
        dropped; the next send then failed with BrokenPipeError and took the
        whole feed down (2026-12-11). Both commands used here are safe to send
        twice: imports overwrite by hour, and the other only reads.
        """
        import websocket

        for attempt in (1, 2):
            self.next_id += 1
            try:
                self.ws.send(json.dumps({"id": self.next_id, **message}))
                return json.loads(self.ws.recv())
            except (OSError, websocket.WebSocketException):
                if attempt == 2:
                    raise
                print("Home Assistant connection lost, reconnecting", flush=True)
                self._connect()

    def import_stats(self, rows):
        for i in range(0, len(rows), 500):
            reply = self._request({
                "type": "recorder/import_statistics",
                "metadata": self.metadata,
                "stats": rows[i:i + 500],
            })
            if not reply.get("success"):
                raise RuntimeError(f"import_statistics failed: {reply}")

    def _sums(self, start, end, period):
        iso = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isoformat()
        reply = self._request({
            "type": "recorder/statistics_during_period",
            "start_time": iso(start),
            "end_time": iso(end),
            "statistic_ids": [self.metadata["statistic_id"]],
            "period": period,
            "types": ["sum"],
        })
        if not reply.get("success"):
            raise RuntimeError(f"statistics_during_period failed: {reply}")
        return reply["result"].get(self.metadata["statistic_id"], [])

    def sum_before(self, start):
        """The sum Home Assistant holds for the last hour before `start`, or 0.

        The captures on disk are pruned, so the feed no longer sees every hour
        since the first one: its running sum has to continue from what was
        imported before, or the first hour it does see would restart at 0 and
        the energy dashboard would read the drop as negative use.
        """
        rows = [r for r in self._sums(start - 32 * 86400, start, "hour") if r["end"] <= start * 1000]
        if not rows:
            # Nothing in the last month: the latest earlier month's row ends
            # with the sum of its last hour.
            rows = [r for r in self._sums(946684800, start, "month") if r["end"] <= start * 1000]
        return rows[-1]["sum"] if rows else 0.0


def read_secret(path):
    with open(path) as f:
        return f.read().strip()


def statistic_rows(hours, already, first=None, base=0.0):
    """Rows whose cumulative sum is new or changed since the last import.

    The sum runs over known hours only, so a missing hour adds nothing rather
    than being guessed; when a late packet fills it, every later sum moves and
    is re-sent (import_statistics overwrites by start). It starts at `base`, the
    sum already imported before hour `first`; hours before `first` are not sent,
    since their sums were fixed by an earlier run.
    """
    rows, total = [], base
    for start in sorted(hours):
        if first is not None and start < first:
            continue
        total = round(total + hours[start], 2)
        if already.get(start) != total:
            iso = datetime.datetime.fromtimestamp(start, datetime.timezone.utc).isoformat()
            rows.append({"start": iso, "state": hours[start], "sum": total})
            already[start] = total
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--data-dir", default=".")
    ap.add_argument("--meter", required=True, help="LAN ID from the meter's label, decimal (e.g. 123456)")
    ap.add_argument("--mqtt-host")
    ap.add_argument("--mqtt-port", type=int, default=1883)
    ap.add_argument("--mqtt-user")
    ap.add_argument("--mqtt-password-file")
    ap.add_argument("--ha-url", help="ws://host:8123/api/websocket")
    ap.add_argument("--ha-token-file")
    ap.add_argument("--once", action="store_true", help="replay the pcaps, send, and exit")
    ap.add_argument("--dry-run", action="store_true", help="print what would be sent; connect to nothing")
    args = ap.parse_args()

    lan_dec = int(args.meter)
    meter = Meter(lan_dec)
    mqtt = ha = None
    if not args.dry_run:
        mqtt = Mqtt(args, lan_dec) if args.mqtt_host else None
        ha = HomeAssistant(args, lan_dec) if args.ha_url else None

    sent = {}
    last_register = None
    anchor = None  # (first hour sent, sum imported before it), set once

    def flush():
        nonlocal last_register, anchor
        if anchor is None and meter.hours:
            first = min(meter.hours)
            anchor = (first, ha.sum_before(first) if ha else 0.0)
            print(f"continuing from sum {anchor[1]} kWh before {datetime.datetime.fromtimestamp(first, datetime.timezone.utc).isoformat()}", flush=True)
        rows = statistic_rows(meter.hours, sent, *anchor) if anchor else []
        if rows:
            if ha:
                ha.import_stats(rows)
            print(f"statistics: {len(rows)} rows, {rows[0]['start']} .. {rows[-1]['start']}, sum {rows[-1]['sum']} kWh", flush=True)
        if meter.register is not None and meter.register != last_register:
            if mqtt:
                mqtt.register(meter.register, meter.register_at)
            print(f"register: {meter.register} kWh at {datetime.datetime.fromtimestamp(meter.register_at).isoformat()}", flush=True)
            last_register = meter.register

    files = pcaps(args.data_dir)
    if not files:
        sys.exit(f"no elster-*.pcap in {args.data_dir}")
    for path in files[:-1]:
        old = Pcap(path)
        for ts, pkt in old.records():
            meter.packet(ts, pkt)
        old.close()
    current = files[-1]
    f = Pcap(current)
    while True:
        for ts, pkt in f.records():
            meter.packet(ts, pkt)
        flush()
        if args.once:
            return
        time.sleep(5)
        newest = pcaps(args.data_dir)[-1]
        if newest != current:  # elster-rx restarted and opened a new file
            for ts, pkt in f.records():
                meter.packet(ts, pkt)
            f.close()
            current, f = newest, Pcap(newest)


if __name__ == "__main__":
    main()
