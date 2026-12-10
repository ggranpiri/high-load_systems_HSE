locals {
  values_dir = "${path.module}/../../values"
}
resource "kubernetes_namespace_v1" "apps" {
  metadata {
    name = "mentoria"
    labels = {
      "istio-injection" = "enabled"
    }
  }
}
resource "kubernetes_service_account_v1" "apps" {
  metadata {
    name      = "mentoria-apps"
    namespace = kubernetes_namespace_v1.apps.metadata[0].name
    annotations = {
      "eks.amazonaws.com/role-arn" = var.connection.app_role_arn
    }
  }
}
resource "kubernetes_config_map_v1" "runtime" {
  metadata {
    name      = "mentoria-runtime"
    namespace = kubernetes_namespace_v1.apps.metadata[0].name
  }
  data = {
    ACTIVE_REGION                 = tostring(var.active)
    AWS_REGION                    = var.connection.region
    POSTGRES_SHARDS_JSON          = jsonencode(var.connection.postgres)
    POSTGRES_DR_SHARDS_JSON       = jsonencode(var.connection.postgres_dr)
    REDIS_ENDPOINT                = var.connection.cache_endpoint
    REDIS_AUTH_SECRET_ARN         = var.connection.cache_secret_arn
    POSTGRES_SECRET_ARNS_JSON     = jsonencode(var.connection.postgres_secret_arns)
    REDIS_TLS                     = "true"
    KAFKA_BROKERS                 = var.connection.kafka_brokers
    KAFKA_SECURITY_PROTOCOL       = "SSL"
    KAFKA_ACKS                    = "all"
    OBJECT_BUCKET                 = var.connection.bucket
    OBJECT_DR_BUCKET              = var.peer_bucket
    OBJECT_WRITE_MODE             = var.environment == "prod" ? "sync-dual" : "single"
    DR_MAX_LAG_SECONDS            = "240"
    DR_LAG_PROBE_INTERVAL_SECONDS = "30"
  }
}
resource "kubernetes_secret_v1" "runtime" {
  metadata {
    name      = "mentoria-runtime"
    namespace = kubernetes_namespace_v1.apps.metadata[0].name
  }
  data = { for k, v in var.runtime_secrets : k => v if !contains(["TLS_CERT", "TLS_KEY"], k) }
}
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
  }
  storage_provisioner    = "ebs.csi.aws.com"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3",
    encrypted = "true"
  }
}
resource "helm_release" "base" {
  name             = "istio-base"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "base"
  version          = "1.32.0"
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
}
resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "istiod"
  version          = "1.32.0"
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${local.values_dir}/istiod-values-${var.environment}.yaml")]
  depends_on       = [helm_release.base]
}
resource "helm_release" "lb" {
  name             = "aws-load-balancer-controller"
  repository       = "https://aws.github.io/eks-charts"
  chart            = "aws-load-balancer-controller"
  version          = "3.7.1"
  namespace        = "kube-system"
  create_namespace = true
  values = [file("${local.values_dir}/lb-values-${var.environment}.yaml"), yamlencode({
    clusterName = var.connection.cluster_name
    region      = var.connection.region
    vpcId       = var.connection.vpc_id
    serviceAccount = {
      create = true,
      name   = "aws-load-balancer-controller",
      annotations = {
        "eks.amazonaws.com/role-arn" = var.connection.lb_role_arn
      }
    }
  })]
}
resource "helm_release" "gateway" {
  name             = "istio-ingressgateway"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "gateway"
  version          = "1.32.0"
  namespace        = "istio-ingress"
  create_namespace = true
  values = [file("${local.values_dir}/gateway-values-${var.environment}.yaml"), yamlencode({
    service = {
      annotations = {
        "service.beta.kubernetes.io/aws-load-balancer-subnets"         = join(",", var.connection.public_subnets)
        "service.beta.kubernetes.io/aws-load-balancer-eip-allocations" = join(",", var.connection.ingress_eips)
      }
    }
  })]
  depends_on = [helm_release.istiod, helm_release.lb]
}
resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "94.7.1"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file(var.monitoring_values_file)]
  depends_on       = [kubernetes_storage_class_v1.gp3, helm_release.ebs]
}
resource "helm_release" "metrics" {
  name             = "metrics-server"
  repository       = "https://kubernetes-sigs.github.io/metrics-server/"
  chart            = "metrics-server"
  version          = "3.14.0"
  namespace        = "kube-system"
  create_namespace = true
  values           = [file("${local.values_dir}/metrics-values-${var.environment}.yaml")]
}
resource "helm_release" "applications" {
  name      = "mentoria"
  chart     = abspath("${path.module}/../../../../deploy/mentoria")
  namespace = kubernetes_namespace_v1.apps.metadata[0].name
  values = [file("${path.module}/../../../../deploy/mentoria/values-${var.environment}.yaml"), yamlencode({
    global = {
      domain            = var.domain,
      certificateSecret = var.certificate_secret, jwtIssuer = var.runtime_secrets["JWT_ISSUER"], jwksUri = var.runtime_secrets["JWT_JWKS_URL"]
    }
  })]
  depends_on = [helm_release.istiod, helm_release.gateway, helm_release.monitoring, helm_release.metrics, kubernetes_config_map_v1.runtime, kubernetes_secret_v1.runtime, kubernetes_secret_v1.ingress_tls]
}
resource "helm_release" "ebs" {
  name             = "aws-ebs-csi-driver"
  repository       = "https://kubernetes-sigs.github.io/aws-ebs-csi-driver"
  chart            = "aws-ebs-csi-driver"
  version          = "2.69.0"
  namespace        = "kube-system"
  create_namespace = true
  values = [file("${local.values_dir}/ebs-values-${var.environment}.yaml"), yamlencode({
    controller = {
      serviceAccount = {
        annotations = {
          "eks.amazonaws.com/role-arn" = var.connection.ebs_role_arn
        }
      }
    }
  })]
}

resource "kubernetes_secret_v1" "ingress_tls" {
  metadata {
    name      = var.certificate_secret
    namespace = "istio-ingress"
  }
  type       = "kubernetes.io/tls"
  data       = { "tls.crt" = var.runtime_secrets["TLS_CERT"], "tls.key" = var.runtime_secrets["TLS_KEY"] }
  depends_on = [helm_release.gateway]
}
