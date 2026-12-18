#!/usr/bin/env python3
"""List the newest versions of a Helm chart with their age, flagging those inside the 72h soak.

usage: chart_ages.py <repo-url> <chart> [count]
e.g.   chart_ages.py https://prometheus-community.github.io/helm-charts kube-prometheus-stack 8
"""
import datetime
import re
import sys
import urllib.request

import yaml


def parse(value):
    if isinstance(value, datetime.datetime):
        moment = value
    else:
        text = re.sub(r"\.(\d+)", lambda m: "." + (m.group(1) + "000000")[:6], str(value).replace("Z", "+00:00"))
        moment = datetime.datetime.fromisoformat(text)
    return moment if moment.tzinfo else moment.replace(tzinfo=datetime.timezone.utc)


repo, chart = sys.argv[1].rstrip("/"), sys.argv[2]
count = int(sys.argv[3]) if len(sys.argv) > 3 else 8
entries = yaml.safe_load(urllib.request.urlopen(f"{repo}/index.yaml", timeout=60).read())["entries"][chart]
now = datetime.datetime.now(datetime.timezone.utc)
for entry in sorted(entries, key=lambda e: parse(e["created"]), reverse=True)[:count]:
    hours = (now - parse(entry["created"])).total_seconds() / 3600
    print(f"{entry['version']:<12} app {str(entry.get('appVersion')):<14} {hours:6.0f}h  {'ok' if hours >= 72 else 'SOAK'}")
