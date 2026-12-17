#!/usr/bin/env python3
"""HW4 checks without a cluster: all releases, CRDs, budgets, scraping and rules."""
import json,os,re
from pathlib import Path
import yaml
import validate as platform
R=platform.ROOT
BUILD=R/'build/hw4'
PROMTOOL=os.environ.get('PROMTOOL','promtool')


def budgets():
 text=(R/'docs/2-architecture.md').read_text().split('### Таймауты связей')[1].split('### S1:')[0]
 result={}
 for line in text.splitlines():
  cells=[p.strip() for p in line.strip('|').split('|')]
  if len(cells)!=3:continue
  m=re.search(r'1×([\d ]+) ≤',cells[2])
  if not m:continue
  for part in cells[0].split(', '):
   span=re.fullmatch(r'(\d+)([a-z])–\d*([a-z])',part)
   keys=[part] if not span else [span[1]+chr(i) for i in range(ord(span[2]),ord(span[3])+1)]
   result.update({k:int(m[1].replace(' ','')) for k in keys})
 return result


def behavior_checks(env,apps,observability,gateway):
 configs=platform.read_yaml(R/'deploy/mentoria/values.yaml')['traffic']['routes']
 source_budgets=budgets()
 operations={op['operationId'] for file in (R/'api').glob('*-service.openapi.yaml') for path in platform.read_yaml(file)['paths'].values() for method,op in path.items() if method in ['get','post','patch','put','delete']}
 assert {r['name'] for r in configs}==operations
 docs=platform.documents(apps)
 vs={x['metadata']['name']:x['spec'] for x in docs if x['kind']=='VirtualService'}
 by_name={r['name']:r for r in vs['mentoria-ingress']['http']}
 assert set(by_name)==operations
 for item in configs:
  assert item['budgetMs']==source_budgets[item['edge']],item['edge']
  for route in [by_name[item['name']],next(x for x in vs['mesh-'+item['service']]['http'] if x['name']==item['name'])]:
   assert route['timeout']==f'{source_budgets[item["edge"]]}ms'
   assert route['retries']=={'attempts':0,'perTryTimeout':route['timeout'],'backoff':'25ms'}
   assert route['match'][0]['method']['exact']==item['method']
   assert route['match'][0]['uri']['regex']==item['path']
  assert item['method'] in ['GET','PUT','POST','PATCH','DELETE']
 strict=next(x['spec'] for x in docs if x['kind']=='PeerAuthentication' and x['metadata']['name']=='default')
 exception=next(x['spec'] for x in docs if x['kind']=='PeerAuthentication' and x['metadata']['name']=='application-metrics')
 assert strict['mtls']['mode']=='STRICT'
 assert exception['mtls']['mode']=='STRICT' and exception['portLevelMtls']=={'8081':{'mode':'DISABLE'}}
 assert not any(x['kind']=='PodMonitor' for x in docs),'Old per-service monitors would duplicate scraping'
 dep=[x for x in docs if x['kind']=='Deployment']
 assert len(dep)==7
 for x in dep:
  pod=x['spec']['template']
  assert pod['metadata']['labels']['mentoria.io/component']=='application'
  assert pod['metadata']['annotations']['prometheus.istio.io/merge-metrics']=='false'
  assert any(p['name']=='metrics' and p['containerPort']==8081 for p in pod['spec']['containers'][0]['ports'])
 settings=platform.read_yaml(R/f'infra/platform/monitoring-values-{env}.yaml')['prometheus']['prometheusSpec']
 monitors=[x for x in platform.documents(observability) if x['kind']=='PodMonitor']
 assert len(monitors)==3
 assert settings['podMonitorSelector']['matchLabels']=={'mentoria-monitoring':'true'}
 assert settings['ruleSelector']['matchLabels']=={'mentoria-monitoring':'true'}
 for x in monitors:
  assert x['metadata']['labels']['mentoria-monitoring']=='true'
  ep=x['spec']['podMetricsEndpoints'][0]
  assert ep['interval']=='15s' and ep['scrapeTimeout']=='10s'
 gateway_pod=next(x['spec']['template'] for x in platform.documents(gateway) if x['kind']=='Deployment')
 assert any(p['name']=='http-envoy-prom' and p['containerPort']==15090 for p in gateway_pod['spec']['containers'][0]['ports'])
 assert 1000 in json.loads(gateway_pod['metadata']['annotations']['sidecar.istio.io/statsHistogramBuckets'])['istio']
 istio=platform.read_yaml(R/f'infra/platform/values/istiod-values-{env}.yaml')['meshConfig']
 assert istio['defaultHttpRetryPolicy']['attempts']==istio['defaultInboundHttpRetryPolicy']['attempts']==0
 assert not istio['enablePrometheusMerge']
 if env=='prod':
  assert settings['retention']=='35d' and settings['retentionSize']=='350GB'
  assert settings['storageSpec']['volumeClaimTemplate']['spec']['resources']['requests']['storage']=='400Gi'
  # 600k series, 15-second scrapes, 2 bytes/sample, +30% index/WAL reserve.
  estimated=600000*35*86400/15*2*1.3
  assert estimated < 400*1024**3 and estimated < 350*10**9
 print(env,'contracts/budgets, mTLS, discovery, metrics bucket and retention: OK')


def main():
 BUILD.mkdir(parents=True,exist_ok=True)
 platform.main()
 charts=platform.charts()
 paths=[]
 crds=[]
 for name in ['application','appproject']:
  file=platform.download(f'https://raw.githubusercontent.com/argoproj/argo-cd/v{platform.VERSIONS["argocd"]}/manifests/crds/{name}-crd.yaml',f'argocd-{name}-crd.yaml')
  crds.append(file)
 platform.schemas(crds)
 for env in ['dev','prod']:
  val=R/f'monitoring/values-{env}.yaml'
  platform.run([platform.HELM,'lint',R/'monitoring','-f',val])
  observed=platform.render('mentoria-observability',R/'monitoring','monitoring',env,val)
  paths.append(observed)
  apps=platform.BUILD/f'mentoria-{env}.yaml'
  behavior_checks(env,apps,observed,platform.BUILD/f'istio-ingressgateway-{env}.yaml')
  for key,chart in charts.items():
   values=None if key=='base' else R/(f'infra/platform/monitoring-values-{env}.yaml' if key=='monitoring' else f'infra/platform/values/{key}-values-{env}.yaml')
   args=[platform.HELM,'lint',chart]
   if values:args += ['-f',values]
   if key=='lb':args += ['--set','clusterName=mentoria-example,region=eu-central-1,vpcId=vpc-example']
   platform.run(args)
  # Extract spec; PrometheusRule itself is not a promtool rules file.
  rule=next(x for x in platform.documents(observed) if x['kind']=='PrometheusRule')
  rulefile=BUILD/f's1-rules-{env}.yaml'
  rulefile.write_text(yaml.safe_dump(rule['spec'],sort_keys=False,allow_unicode=True))
  platform.run([PROMTOOL,'check','rules',rulefile])
  tests=platform.read_yaml(R/'monitoring/tests/s1.test.yaml')
  monthly=[t for t in tests['tests'] if t['name']=='full-30-days-not-last-day']
  tests['tests']=[t for t in tests['tests'] if t not in monthly]
  tests['rule_files']=[str(rulefile)]
  testfile=BUILD/f's1-test-{env}.yaml';testfile.write_text(yaml.safe_dump(tests,sort_keys=False,allow_unicode=True))
  platform.run([PROMTOOL,'test','rules',testfile])
  # The same monthly expressions are tested without simulating 30s burn rules for 30 days.
  monthfile=BUILD/f's1-month-{env}.yaml'
  monthfile.write_text(yaml.safe_dump({'groups':[g for g in rule['spec']['groups'] if g['name'].endswith('.month')]},sort_keys=False))
  monthtest=BUILD/f's1-month-test-{env}.yaml'
  monthtest.write_text(yaml.safe_dump({'rule_files':[str(monthfile)],'evaluation_interval':'1h','tests':monthly},sort_keys=False,allow_unicode=True))
  platform.run([PROMTOOL,'test','rules',monthtest])
 # Projects and destinations must authorize every resource without wildcard namespace rights.
 manifests=[]
 for path in sorted((R/'deploy/argocd').glob('*.yaml')):manifests.extend(platform.documents(path));paths.append(path)
 projects={x['metadata']['name']:x['spec'] for x in manifests if x['kind']=='AppProject'}
 apps=[x for x in manifests if x['kind']=='Application']
 assert len(apps)==6
 for app in apps:
  s=app['spec'];proj=projects[s['project']];env='dev' if s['project'].endswith('dev') else 'prod'
  assert s['source']['repoURL'] in proj['sourceRepos']
  assert s['destination'] in proj['destinations']
  assert 'RespectIgnoreDifferences=true' in s['syncPolicy']['syncOptions']
  assert proj['clusterResourceBlacklist']==[{'group':'*','kind':'*'}]
  if env=='prod':assert s['source']['targetRevision']=='hw4-v1' and 'automated' not in s['syncPolicy']
  else:assert s['source']['targetRevision']=='hw4' and s['syncPolicy']['automated']=={'prune':True,'selfHeal':True,'allowEmpty':False}
  if s['source']['path']=='deploy/mentoria':
   resourcefile=platform.BUILD/f'mentoria-{env}.yaml'
   if env=='prod':assert len(s['ignoreDifferences'])==5
  else:resourcefile=platform.BUILD/f'mentoria-observability-{env}.yaml'
  for resource in platform.documents(resourcefile):
   group=resource['apiVersion'].split('/')[0] if '/' in resource['apiVersion'] else ''
   assert {'group':group,'kind':resource['kind']} in proj['namespaceResourceWhitelist'],resource['kind']
   ns=resource['metadata'].get('namespace',s['destination']['namespace'])
   assert {'server':s['destination']['server'],'namespace':ns} in proj['destinations']
 platform.validate_manifests(crds+paths)
 print('All HW4 checks passed; no cluster was contacted and no resources were created.')


if __name__=='__main__':main()
