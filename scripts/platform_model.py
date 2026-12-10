#!/usr/bin/env python3
"""Resource estimates from HW1/HW2; no cloud API calls or measured benchmarks."""
from __future__ import annotations

import csv
import json
import math
import re
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TARGET = 0.65
RETRY_RESERVE = 1.05


def workload():
    result = {}
    for line in (ROOT / 'docs/1-requirements.md').read_text().splitlines():
        parts = [p.strip() for p in line.strip('|').split('|')]
        if parts and re.fullmatch(r'S[1-5] / [A-Z][0-9]', parts[0]):
            key = parts[0].split(' / ')[1]
            result[key] = int(parts[2].replace(' ', '')) * 4 / 86400
    assert len(result) == 28, len(result)
    return result


def triple(n):
    return math.ceil(n / 3) * 3


def calculate():
    w = workload()
    # CPU seconds per operation: an explicit engineering hypothesis, not a test result.
    costs = {
        'learning-service': {'L1': .003, 'L2': .0008, 'L3': .002, 'L4': .004,
                             'L5': .0005, 'L6': .0015, 'L7': .004, 'L8': .003},
        'lesson-service': {'V1': .001, 'V2': .0005},
        'ai-service': {'A1': .001, 'A2': .0005, 'A3': .001, 'A4': .001},
        'messenger-service': {'M0': .0005, 'M1': .002 + 9 * .00008,
                              'M2': .003, 'M3': .001, 'M4': .001,
                              'M5': .0005, 'M6': .001, 'H1': .000015},
        'board-service': {'B0': .0005, 'B1': .0005,
                          'B2': .0006 + 4 * .00008 + .005 / 200,
                          'B3': .0005, 'B4': .0003, 'H2': .000015},
    }
    resources = {
        'learning-service': (4, 8192), 'lesson-service': (.5, 1024),
        'ai-service': (2, 2048), 'messenger-service': (4, 4096),
        'board-service': (4, 4096), 'outbox-relay': (2, 1024),
        'background-worker': (2, 4096), 'gateway': (4, 4096),
    }
    demand = {name: sum(w[k] * t for k, t in c.items()) for name, c in costs.items()}
    event_rate = w['A1'] + w['L4'] + w['M1'] + w['L7'] + w['L6'] + .2 * w['V1']
    demand['outbox-relay'] = event_rate * .0005
    demand['background-worker'] = ((event_rate - w['A1']) * .0006
                                    + w['A1'] * (.03 + .1 * .2))
    http_rate = sum(v for k, v in w.items() if not k.startswith('H'))
    heartbeat = w['H1'] + w['H2']
    frames = 9*w['M1'] + 4*w['B2'] + 18*w['M0'] + 8*w['B0']
    # 0.2 ms/HTTP, 0.02 ms/server frame, 0.015 ms/Ping; 0.1 core/100 MB/s.
    demand['gateway'] = http_rate * .0002 + frames * .00002 + heartbeat * .000015 + 8449.861 / 100 * .1
    services = {}
    for name, (cpu, memory) in resources.items():
        need = demand[name] * RETRY_RESERVE
        raw = max(1, math.ceil(need / (cpu * TARGET)))
        if name == 'background-worker':
            raw = max(raw, math.ceil(w['A1'] * 90 / 512))
        minimum = triple(math.ceil(1.5 * raw))
        maximum = triple(2 * raw)
        fixed = name in ('lesson-service', 'ai-service')
        if fixed:
            minimum = maximum = max(3, minimum)
        services[name] = dict(cpu=cpu, memory_mib=memory, demand_cpu=need,
                              required=raw, minimum=minimum, maximum=maximum,
                              hpa=not fixed,
                              proxy_memory_mib=2048 if name == "messenger-service" else 256)
        assert minimum - math.ceil(minimum / 3) >= raw
    # 7 application pods + their sidecars. Gateway is itself Envoy, not another sidecar.
    dev = {'learning-service': (.25, 512), 'lesson-service': (.1, 256),
           'ai-service': (.1, 256), 'messenger-service': (.25, 512),
           'board-service': (.25, 512), 'outbox-relay': (.1, 256),
           'background-worker': (.25, 512)}
    peak_cpu = sum(s['maximum'] * (s['cpu'] + (0 if n == 'gateway' else .5))
                   for n, s in services.items())
    peak_memory = sum(s['maximum'] * (s['memory_mib'] + (0 if n == 'gateway' else s['proxy_memory_mib']))
                      for n, s in services.items())
    # istiod, monitoring including config-reloader, metrics-server, LB controller.
    platform_cpu, platform_memory = 6.62, 16256
    canary_cpu, canary_memory = 4.5, 8448
    cpu_total = peak_cpu + platform_cpu + canary_cpu
    mem_total = peak_memory + platform_memory + canary_memory
    # 10% spare nodes; the entire max-HPA set must still fit in two of three AZs.
    per_zone = math.ceil(max(cpu_total / 120, mem_total / (2*240*1024)) * 1.1)
    daemon_cpu = 3 * per_zone * .03
    daemon_memory = 3 * per_zone * 104
    return dict(services=services, workload=w, event_rate=event_rate,
                http_rate=http_rate, frames=frames, dev=dev,
                requests=dict(app_cpu=peak_cpu, app_memory_mib=peak_memory,
                              platform_cpu=platform_cpu, platform_memory_mib=platform_memory,
                              canary_cpu=canary_cpu, canary_memory_mib=canary_memory,
                              daemon_cpu=daemon_cpu, daemon_memory_mib=daemon_memory,
                              total_cpu=cpu_total+daemon_cpu, total_memory_mib=mem_total+daemon_memory),
                nodes_per_zone=per_zone,
                dev_cpu=sum(x[0]+.1 for x in dev.values())+.5+.5+.1+.1+.06+.03,
                dev_memory_mib=sum(x[1]+128 for x in dev.values())+512+1024+128+128+192+104)


def placement(model, zones):
    """Explicit first-fit-decreasing placement, with per-service zone skew <= 1."""
    nodes = [[dict(cpu=.03, memory=104, pods=Counter({"ebs-csi-node": 1})) for _ in range(model['nodes_per_zone'])]
             for _ in range(zones)]
    tasks = []
    for name, s in model['services'].items():
        cpu = s['cpu'] + (0 if name == 'gateway' else .5)
        memory = s['memory_mib'] + (0 if name == 'gateway' else s['proxy_memory_mib'])
        tasks.append((name, s['maximum'], cpu, memory))
    tasks += [('istiod', 3, 1, 2048), ('prometheus', 2, .8, 3712),
              ('prometheus-operator', 1, .4, 768), ('metrics-server', 2, .5, 512),
              ('aws-load-balancer-controller', 2, .25, 256),
              ('ebs-csi-controller', 2, .06, 192),
              ('learning-canary-reserve', 1, 4.5, 8448)]
    for name, replicas, cpu, memory in sorted(tasks, key=lambda x: -x[2]):
        for i in range(replicas):
            zone = i % zones
            node = next((n for n in nodes[zone]
                         if n['cpu']+cpu <= 60+1e-8 and n['memory']+memory <= 240*1024
                         and sum(n['pods'].values()) < 100), None)
            assert node is not None, (zones, name, model['nodes_per_zone'])
            node['cpu'] += cpu; node['memory'] += memory; node['pods'][name] += 1
    return nodes


def write_calculations():
    m = calculate()
    dest = ROOT / 'docs/calculations'
    dest.mkdir(parents=True, exist_ok=True)
    (dest/'platform-resources.json').write_text(json.dumps(m, indent=2, ensure_ascii=False)+'\n')
    with (dest/'node-placement.csv').open('w', newline='') as f:
        out = csv.writer(f, lineterminator="\n")
        out.writerow(['mode','zone','node','requested_cpu','requested_memory_mib','pods'])
        for count, mode in [(3,'normal'), (2,'one-zone-failed')]:
            for z, nodes in enumerate(placement(m,count)):
                for i,n in enumerate(nodes):
                    out.writerow([mode,z+1,i+1,round(n['cpu'],3),n['memory'],
                                  ';'.join(f'{k}={v}' for k,v in sorted(n['pods'].items()))])
    return m


if __name__ == '__main__':
    m=write_calculations()
    for name,s in m['services'].items():
        print(name, 'CPU demand',round(s['demand_cpu'],2),
              'replicas',s['required'],s['minimum'],s['maximum'])
    print('REQUESTS',m['requests'],'NODES/AZ',m['nodes_per_zone'])
    print('DEV',m['dev_cpu'],m['dev_memory_mib'])
