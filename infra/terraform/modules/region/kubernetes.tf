data "aws_caller_identity" "this" {
}
resource "aws_iam_role" "cluster" {
  name = "${var.name}-eks"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = "sts:AssumeRole",
      Principal = {
        Service = "eks.amazonaws.com"
      }
    }]
  })
}
resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}
resource "aws_eks_cluster" "this" {
  name     = var.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn
  vpc_config {
    subnet_ids              = [for z in var.zones : aws_subnet.private[z].id]
    endpoint_private_access = true
    endpoint_public_access  = true
  }
  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }
  depends_on = [aws_iam_role_policy_attachment.cluster]
}
resource "aws_iam_role" "nodes" {
  name = "${var.name}-nodes"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = "sts:AssumeRole",
      Principal = {
        Service = "ec2.amazonaws.com"
      }
    }]
  })
}
resource "aws_iam_role_policy_attachment" "nodes" {
  for_each   = toset(["AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryReadOnly"])
  role       = aws_iam_role.nodes.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}
resource "aws_eks_node_group" "apps" {
  for_each        = local.node_zones
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${var.name}-${each.key}"
  node_role_arn   = aws_iam_role.nodes.arn
  subnet_ids      = [aws_subnet.private[each.key].id]
  instance_types  = [var.node_type]
  ami_type        = "AL2023_x86_64_STANDARD"
  disk_size       = local.prod ? 100 : 40
  labels = {
    workload = "mentoria"
  }
  scaling_config {
    desired_size = var.nodes_per_zone
    min_size     = var.nodes_per_zone
    max_size     = var.nodes_per_zone
  }
  update_config {
    max_unavailable = 1
  }
  depends_on = [aws_iam_role_policy_attachment.nodes]
}
resource "aws_iam_openid_connect_provider" "this" {
  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
}
locals {
  oidc = replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
}
resource "aws_iam_role" "lb" {
  name = "${var.name}-lb-controller"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = "sts:AssumeRoleWithWebIdentity",
      Principal = {
        Federated = aws_iam_openid_connect_provider.this.arn
      },
      Condition = {
        StringEquals = {
          "${local.oidc}:aud" = "sts.amazonaws.com", "${local.oidc}:sub" = "system:serviceaccount:kube-system:aws-load-balancer-controller"
        }
      }
    }]
  })
}
resource "aws_iam_role_policy" "lb" {
  role   = aws_iam_role.lb.id
  policy = file("${path.module}/lb-iam-policy.json")
}
resource "aws_iam_role" "apps" {
  name = "${var.name}-applications"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = "sts:AssumeRoleWithWebIdentity",
      Principal = {
        Federated = aws_iam_openid_connect_provider.this.arn
      },
      Condition = {
        StringEquals = {
          "${local.oidc}:aud" = "sts.amazonaws.com", "${local.oidc}:sub" = "system:serviceaccount:mentoria:mentoria-apps"
        }
      }
    }]
  })
}
resource "aws_iam_role_policy" "apps" {
  role = aws_iam_role.apps.id
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Effect   = "Allow",
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
        Resource = ["arn:aws:s3:::mentoria-${var.environment}-*-${var.bucket_suffix}/*"]
      },
      {
        Effect   = "Allow",
        Action   = ["secretsmanager:GetSecretValue"],
        Resource = ["arn:aws:secretsmanager:*:${data.aws_caller_identity.this.account_id}:secret:mentoria-${var.environment}/*", "arn:aws:secretsmanager:*:${data.aws_caller_identity.this.account_id}:secret:mentoria-${var.environment}-dr/*"]
      },
      {
        Effect   = "Allow",
        Action   = ["cloudwatch:GetMetricData", "cloudwatch:GetMetricStatistics"],
        Resource = "*"
      }
    ]
  })
}
resource "aws_iam_role" "ebs" {
  name = "${var.name}-ebs-csi"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = "sts:AssumeRoleWithWebIdentity",
      Principal = {
        Federated = aws_iam_openid_connect_provider.this.arn
      },
      Condition = {
        StringEquals = {
          "${local.oidc}:aud" = "sts.amazonaws.com", "${local.oidc}:sub" = "system:serviceaccount:kube-system:ebs-csi-controller-sa"
        }
      }
    }]
  })
}
resource "aws_iam_role_policy_attachment" "ebs" {
  role       = aws_iam_role.ebs.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
