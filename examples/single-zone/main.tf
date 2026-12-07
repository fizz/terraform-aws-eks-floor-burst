# One zone: two floor nodes, up to four burst nodes.
#
# Two floor nodes, not one. An add-on with a required pod anti-affinity cannot roll out on a
# one-node floor: the running pod's rule rejects its own replacement. See "Lessons" in the README.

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

variable "subnet_id" {
  description = "One private subnet in the zone below."
  type        = string
  default     = "subnet-0123456789abcdef0"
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
  instance_types    = ["t4g.large"]
  label_prefix      = "example.com"
  ami_type          = "AL2023_ARM_64_STANDARD"

  # Match the cluster's minor version.
  cluster_autoscaler_image_tag = "v1.33.0"

  zones = {
    "${var.region}a" = {
      subnet_ids = [var.subnet_id]
      floor_size = 2
      burst_max  = 4
    }
  }
}

output "burst_toleration" {
  description = "Add to a scale-to-zero workload's pod spec to let it onto burst nodes."
  value       = module.nodes.burst_toleration
}

output "prefer_floor_affinity" {
  description = "Add next to the toleration so the workload fills the floor first."
  value       = module.nodes.prefer_floor_affinity
}
