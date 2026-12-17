#!/usr/bin/env python3
"""HW3: local checks only. Never plan, apply, contact a cluster or create resources."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import urllib.request

import hcl2
from hcl2.utils import SerializationOptions
import yaml

# Official CRD enums contain a bare "="; keep it as a string under YAML 1.1.
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: node.value)

from platform_model import calculate, placement, write_calculations

ROOT = Path(__file__).resolve().parents[1]
BUILD = Path(os.environ.get('VALIDATION_BUILD_DIR', ROOT / 'build/hw3')).resolve()
CACHE = Path(os.environ.get('CHART_CACHE', BUILD / 'charts')).resolve()
VERSIONS = json.loads((ROOT / 'infra/versions.json').read_text())
HELM = os.environ.get('HELM', 'helm')
TOFU = os.environ.get('TOFU', 'tofu')
KUBECONFORM = os.environ.get('KUBECONFORM', 'kubeconform')
K8S = VERSIONS['kubernetes']


def run(args, output=None):
    print('+', ' '.join(map(str, args)), flush=True)
    if output:
        with Path(output).open('w') as stream:
            subprocess.run(list(map(str, args)), cwd=ROOT, check=True, stdout=stream)
    else:
        subprocess.run(list(map(str, args)), cwd=ROOT, check=True)


def read_yaml(path):
    return yaml.safe_load(Path(path).read_text())


def documents(path):
    return [x for x in yaml.safe_load_all(Path(path).read_text()) if x]


def download(url, name):
    dest = CACHE / name
    if not dest.exists():
        print('Downloading', url, flush=True)
        urllib.request.urlretrieve(url, dest)
    return dest


def charts():
    v = VERSIONS
    archive = download(f'https://github.com/istio/istio/releases/download/{v["istio"]}/istio-{v["istio"]}-linux-amd64.tar.gz', 'istio.tar.gz')
    folder = CACHE / f'istio-{v["istio"]}'
    if not folder.exists():
        with tarfile.open(archive) as tf:
            tf.extractall(CACHE, filter='data')
    base = folder / 'manifests/charts'
    result = {'base': base / 'base', 'istiod': base / 'istio-control/istio-discovery', 'gateway': base / 'gateway'}
    for key in result:
        assert read_yaml(result[key] / 'Chart.yaml')['version'] == v['istio']
    result['monitoring'] = download(f'https://github.com/prometheus-community/helm-charts/releases/download/kube-prometheus-stack-{v["kube_prometheus_stack"]}/kube-prometheus-stack-{v["kube_prometheus_stack"]}.tgz', 'prometheus.tgz')
    result['lb'] = download(f'https://aws.github.io/eks-charts/aws-load-balancer-controller-{v["aws_load_balancer_controller"]}.tgz', 'lb.tgz')
    result['metrics'] = download(f'https://github.com/kubernetes-sigs/metrics-server/releases/download/metrics-server-helm-chart-{v["metrics_server"]}/metrics-server-{v["metrics_server"]}.tgz', 'metrics.tgz')
    result['ebs'] = download(f'https://github.com/kubernetes-sigs/aws-ebs-csi-driver/releases/download/helm-chart-aws-ebs-csi-driver-{v["aws_ebs_csi_driver"]}/aws-ebs-csi-driver-{v["aws_ebs_csi_driver"]}.tgz', 'ebs.tgz')
    return result


def render(release, chart, namespace, env, values=None, extra=()):
    path = BUILD / f'{release}-{env}.yaml'
    args = [HELM, 'template', release, chart, '--namespace', namespace, '--kube-version', K8S, '--include-crds']
    if values:
        args += ['-f', values]
    run(args + list(extra), path)
    return path


def schemas(paths):
    """Use exactly the CRD versions bundled with the pinned official charts."""
    # The standalone catalog omits CRD itself; use the Kubernetes release OpenAPI.
    raw = json.loads(download(f'https://raw.githubusercontent.com/kubernetes/kubernetes/v{K8S}/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json', 'kubernetes-crd-openapi.json').read_text())
    crd = {"$ref": "#/components/schemas/io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.CustomResourceDefinition", "components": raw['components']}
    target = BUILD / 'schemas/apiextensions.k8s.io/customresourcedefinition_v1.json'
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(crd))
    for path in paths:
        for doc in documents(path):
            if doc.get('kind') != 'CustomResourceDefinition':
                continue
            spec = doc['spec']
            group = spec['group']
            for version in spec['versions']:
                for name in [spec['names']['kind'], spec['names']['kind'].lower()]:
                    dest = BUILD / 'schemas' / group / f'{name}_{version["name"]}.json'
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_text(json.dumps(version['schema']['openAPIV3Schema']))


def validate_manifests(paths):
    schemas(paths)
    for path in paths:
        run([KUBECONFORM, '-strict', '-summary', '-kubernetes-version', K8S,
             '-schema-location', 'default', '-schema-location',
             str(BUILD / 'schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'), path])


def cpu(value):
    s = str(value)
    return float(s[:-1]) / 1000 if s.endswith('m') else float(s)


def memory(value):
    s = str(value)
    for suffix, factor in [('Gi', 1024), ('Mi', 1), ('Ki', 1/1024)]:
        if s.endswith(suffix):
            return float(s[:-len(suffix)]) * factor
    return float(s) / 1024**2


def check_tfvars():
    for stack in ['terraform', 'platform']:
        folder = ROOT / 'infra' / stack
        declared = {}
        for path in folder.glob('*.tf'):
            for variable in hcl2.loads(path.read_text(), serialization_options=SerializationOptions(strip_string_quotes=True)).get('variable', []):
                declared.update(variable)
        for env in ['dev', 'prod']:
            values = hcl2.loads((folder / f'envs/{env}.tfvars').read_text(), serialization_options=SerializationOptions(strip_string_quotes=True))
            for key, value in values.items():
                assert key in declared, (stack, key)
                kind = str(declared[key]['type']).removeprefix('${').removesuffix('}')
                valid = {'string': isinstance(value, str),
                         'number': isinstance(value, (int, float)) and not isinstance(value, bool),
                         'list(string)': isinstance(value, list) and all(isinstance(x, str) for x in value)}
                assert valid.get(kind, False), (stack, key, kind, value)
            required = {k for k, v in declared.items() if 'default' not in v}
            assert required - values.keys() <= {'runtime_secrets'}
    state_keys = set()
    for stack in ['terraform', 'platform']:
        for env in ['dev', 'prod']:
            x = hcl2.loads((ROOT / f'infra/{stack}/envs/{env}.backend.hcl').read_text(), serialization_options=SerializationOptions(strip_string_quotes=True))
            assert x['encrypt'] and x['use_lockfile']
            state_keys.add(x['key'])
    assert len(state_keys) == 4
    print('tfvars: names/types and four locked backends OK')


def check_resources(rendered):
    model = calculate()
    expected_totals = {}
    for env in ['dev', 'prod']:
        prod = env == 'prod'
        docs = documents(rendered[(env, 'apps')])
        deployments = {d['metadata']['name']: d for d in docs if d['kind'] == 'Deployment'}
        hpas = {d['metadata']['name']: d['spec'] for d in docs if d['kind'] == 'HorizontalPodAutoscaler'}
        pdbs = {d['metadata']['name'] for d in docs if d['kind'] == 'PodDisruptionBudget'}
        total_cpu, total_mem = 0., 0.
        for name, spec in model['services'].items():
            if name == 'gateway':
                continue
            dep = deployments.pop(name)
            pod = dep['spec']['template']
            container = pod['spec']['containers'][0]
            req = container['resources']['requests']
            expected = (spec['cpu'], spec['memory_mib']) if prod else model['dev'][name]
            assert (cpu(req['cpu']), memory(req['memory'])) == expected, name
            assert cpu(container['resources']['limits']['cpu']) == expected[0]*2
            assert memory(container['resources']['limits']['memory']) == expected[1]*2
            assert all(k in container for k in ['startupProbe', 'readinessProbe', 'livenessProbe'])
            assert pod['spec']['terminationGracePeriodSeconds'] == 160
            assert container['lifecycle']['preStop']['sleep']['seconds'] == 10
            annotations = pod['metadata']['annotations']
            assert annotations['sidecar.istio.io/nativeSidecar'] == 'true'
            assert json.loads(annotations['proxy.istio.io/config'])['holdApplicationUntilProxyStarts']
            assert cpu(annotations['sidecar.istio.io/proxyCPU']) == (.5 if prod else .1)
            assert memory(annotations['sidecar.istio.io/proxyMemory']) == (spec['proxy_memory_mib'] if prod else 128)
            if prod:
                assert name in pdbs
                assert pod['spec']['topologySpreadConstraints'][0]['maxSkew'] == 1
            if prod and spec['hpa']:
                hpa = hpas[name]
                assert (hpa['minReplicas'], hpa['maxReplicas']) == (spec['minimum'], spec['maximum'])
                metric = hpa['metrics'][0]['containerResource']
                assert metric['container'] == 'app' and metric['target']['averageUtilization'] == 65
                replicas = spec['maximum']
            else:
                assert name not in hpas
                replicas = spec['maximum'] if prod else 1
                assert dep['spec']['replicas'] == replicas
            total_cpu += replicas * (expected[0] + (.5 if prod else .1))
            total_mem += replicas * (expected[1] + (spec['proxy_memory_mib'] if prod else 128))
        assert not deployments
        # All official chart workloads, with gateway at HPA max; CSI DaemonSet per node.
        for key in ['gateway', 'istiod', 'lb', 'metrics', 'ebs']:
            items = documents(rendered[(env, key)])
            for d in items:
                if d.get('kind') not in ['Deployment', 'DaemonSet']:
                    continue
                if d['kind'] == 'DaemonSet':
                    count = 3*model['nodes_per_zone'] if prod else 1
                    assert 'windows' not in d['metadata']['name']
                else:
                    count = d['spec'].get('replicas', 1)
                    if key == 'gateway' and prod:
                        h = next(x['spec'] for x in items if x['kind'] == 'HorizontalPodAutoscaler')
                        assert (h['minReplicas'], h['maxReplicas']) == (252, 336)
                        count = h['maxReplicas']
                for c in d['spec']['template']['spec']['containers']:
                    total_cpu += count * cpu(c['resources']['requests']['cpu'])
                    total_mem += count * memory(c['resources']['requests']['memory'])
        prom = documents(rendered[(env, 'monitoring')])
        kinds = {d['metadata']['name'] for d in prom if d['kind'] == 'CustomResourceDefinition'}
        assert {'prometheuses.monitoring.coreos.com', 'servicemonitors.monitoring.coreos.com',
                'podmonitors.monitoring.coreos.com', 'prometheusrules.monitoring.coreos.com'} <= kinds
        assert any(d['kind'] == 'Prometheus' for d in prom)
        assert any(d['kind'] == 'Deployment' and 'operator' in d['metadata']['name'] for d in prom)
        settings = read_yaml(ROOT / f'infra/platform/monitoring-values-{env}.yaml')
        ps = settings['prometheus']['prometheusSpec']
        assert ps['storageSpec']['volumeClaimTemplate']['spec']['resources']['requests']['storage'] == ('400Gi' if prod else '10Gi')
        # Includes operator, Prometheus and config-reloader; 128 Mi reserve in prod.
        total_cpu += 2 if prod else .5
        total_mem += 8192 if prod else 1024
        if prod:
            total_cpu += 4.5
            total_mem += 8448
        expected_cpu = model['requests']['total_cpu'] if prod else model['dev_cpu']
        expected_mem = model['requests']['total_memory_mib'] if prod else model['dev_memory_mib']
        assert abs(total_cpu-expected_cpu) < 1e-6, (env, total_cpu, expected_cpu)
        assert total_mem == expected_mem, (env, total_mem, expected_mem)
        expected_totals[env] = dict(cpu=round(total_cpu, 3), memory_mib=total_mem)
    for zones in [3, 2]:
        placement(model, zones)
    cloud = hcl2.loads((ROOT / 'infra/terraform/envs/prod.tfvars').read_text(), serialization_options=SerializationOptions(strip_string_quotes=True))
    assert cloud['nodes_per_zone'] == model['nodes_per_zone'] == 68
    assert cloud['node_type'] == 'm7i.16xlarge'
    assert (cloud['pg_shards'], cloud['pg_storage_gib'], cloud['pg_iops'], cloud['pg_throughput_mib']) == (512, 2048, 20000, 1000)
    assert (cloud['cache_shards'], cloud['cache_node_type'], cloud['kafka_storage_gib']) == (8, 'cache.r7g.2xlarge', 2048)
    topics = (ROOT / 'deploy/mentoria/templates/kafka-init.yaml').read_text()
    assert all(topic in topics for topic in read_yaml(ROOT / 'api/event-bus.asyncapi.yaml')['channels'])
    print('Resource checks / placement / chart CRDs OK:', expected_totals)
    return expected_totals


def main():
    BUILD.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    write_calculations()
    check_tfvars()
    for service in sorted((ROOT / 'deploy/services').iterdir()):
        run([HELM, 'dependency', 'build', '--skip-refresh', service])
    run([HELM, 'dependency', 'build', '--skip-refresh', ROOT / 'deploy/mentoria'])
    official = charts()
    rendered = {}
    paths = []
    for env in ['dev', 'prod']:
        values = ROOT / f'deploy/mentoria/values-{env}.yaml'
        run([HELM, 'lint', ROOT / 'deploy/mentoria', '-f', values])
        rendered[(env, 'apps')] = render('mentoria', ROOT / 'deploy/mentoria', 'mentoria', env, values)
        paths.append(rendered[(env, 'apps')])
        for key, release, namespace in [('base', 'istio-base', 'istio-system'), ('istiod', 'istiod', 'istio-system'), ('gateway', 'istio-ingressgateway', 'istio-ingress'), ('monitoring', 'monitoring', 'monitoring'), ('lb', 'aws-load-balancer-controller', 'kube-system'), ('metrics', 'metrics-server', 'kube-system'), ('ebs', 'aws-ebs-csi-driver', 'kube-system')]:
            val = None if key == 'base' else ROOT / (f'infra/platform/monitoring-values-{env}.yaml' if key == 'monitoring' else f'infra/platform/values/{key}-values-{env}.yaml')
            extra = []
            if key == 'lb':
                extra = ['--set', f'clusterName=mentoria-{env},region=eu-central-1,vpcId=vpc-example', '--set-string', 'serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=arn:aws:iam::111111111111:role/example']
            if key == 'gateway':
                # Actual allocation IDs are unknown before apply; same shape as the TF merge.
                extra = ['--set-string', 'service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-subnets=subnet-example', '--set-string', 'service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-eip-allocations=eipalloc-example']
            if key == 'ebs':
                extra = ['--set-string', 'controller.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=arn:aws:iam::111111111111:role/example']
            path = render(release, official[key], namespace, env, val, extra)
            rendered[(env, key)] = path
            paths.append(path)
    totals = check_resources(rendered)
    validate_manifests(paths)
    for stack in ['terraform', 'platform']:
        run([TOFU, f'-chdir=infra/{stack}', 'fmt', '-check', '-recursive'])
        run([TOFU, f'-chdir=infra/{stack}', 'init', '-backend=false', '-no-color'])
        run([TOFU, f'-chdir=infra/{stack}', 'validate', '-no-color'])
    (BUILD / 'result.json').write_text(json.dumps({'kubernetes': K8S, 'totals': totals, 'result': 'passed'}, indent=2)+'\n')
    print('All HW3 checks passed. No cloud resources were created.')


if __name__ == '__main__':
    main()
