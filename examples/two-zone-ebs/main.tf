# Two zones, for a cluster whose stateful pods keep their data on EBS.
#
# One group per zone follows the cluster-autoscaler AWS cloud provider README, "Common Notes
# and Gotchas": a pod with an EBS-backed Persistent Volume must run in the volume's AZ, so use
# "a single AZ ASG for this use case, or an ASG-per-AZ while enabling
# --balance-similar-node-groups".
#
# The StorageClass below binds volumes late (WaitForFirstConsumer), so a new volume is made in
# the zone where its pod was scheduled rather than in a zone chosen before scheduling.

terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.30"
    }
  }
}

variable "region" {
  description = "Region of the cluster."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Existing EKS cluster."
  type        = string
  default     = "example"
}

variable "subnets_by_zone" {
  description = "Private subnets, keyed by zone."
  type        = map(list(string))
  default = {
    "us-east-1a" = ["subnet-0123456789abcdef0"]
    "us-east-1b" = ["subnet-0fedcba9876543210"]
  }
}

provider "aws" {
  region = var.region
}

data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

data "aws_iam_openid_connect_provider" "this" {
  url = data.aws_eks_cluster.this.identity[0].oidc[0].issuer
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
  }
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
    }
  }
}

module "nodes" {
  source = "../.."

  cluster_name      = var.cluster_name
  oidc_provider_arn = data.aws_iam_openid_connect_provider.this.arn
  instance_types    = ["m7g.large"]
  label_prefix      = "example.net"
  ami_type          = "AL2023_ARM_64_STANDARD"

  cluster_autoscaler_image_tag = "v1.33.0"

  # One floor node per zone keeps a stateful pod in either zone schedulable without waiting for
  # a burst node. Stateful pods should not tolerate the burst taint at all.
  zones = { for zone, subnet_ids in var.subnets_by_zone : zone => {
    subnet_ids = subnet_ids
    floor_size = 1
    burst_max  = 3
  } }

  # Reserve room for one mid-sized pod, so the first wake-up does not wait for a node.
  headroom_replicas = 1
  headroom_cpu      = "1"
  headroom_memory   = "2Gi"
}

resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3-late-binding"
  }

  storage_provisioner    = "ebs.csi.aws.com"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  reclaim_policy         = "Retain"

  parameters = {
    type      = "gp3"
    encrypted = "true"
  }
}

output "burst_asg_names" {
  description = "One per zone. A park removes the autoscaler's discovery tag from these."
  value       = module.nodes.burst_asg_names
}

output "burst_toleration" {
  description = "For stateless scale-to-zero workloads only."
  value       = module.nodes.burst_toleration
}
