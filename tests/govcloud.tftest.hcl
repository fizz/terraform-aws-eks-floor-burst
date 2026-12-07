# The same module in the aws-us-gov partition. Every ARN the module builds must come from
# data.aws_partition; a hard-coded arn:aws: fails at apply in GovCloud.

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition = "aws-us-gov"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-gov-east-1"
    }
  }

  mock_resource "aws_iam_role" {
    override_during = plan
    defaults = {
      arn = "arn:aws-us-gov:iam::111122223333:role/test"
    }
  }
}

mock_provider "helm" {}
mock_provider "kubernetes" {}

variables {
  cluster_name      = "demo"
  oidc_provider_arn = "arn:aws-us-gov:iam::111122223333:oidc-provider/oidc.eks.us-gov-east-1.amazonaws.com/id/EXAMPLE"
  instance_types    = ["t4g.large"]
  ami_type          = "AL2023_ARM_64_STANDARD"
  label_prefix      = "ferkakta.dev"

  cluster_autoscaler_image_tag = "v1.33.0"

  zones = {
    "us-gov-east-1a" = { subnet_ids = ["subnet-a"] }
  }
}

run "managed_policy_arns_use_the_partition" {
  command = plan

  assert {
    condition = alltrue([for attachment in aws_iam_role_policy_attachment.node :
    startswith(attachment.policy_arn, "arn:aws-us-gov:iam::aws:policy/")])
    error_message = "Managed policy ARNs are built from data.aws_partition."
  }

  assert {
    condition     = length(aws_iam_role_policy_attachment.node) == 3
    error_message = "The node role gets the worker, CNI and ECR read-only policies."
  }
}

run "autoscaler_runs_in_the_gov_region" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.cluster_autoscaler[0].values[0]).awsRegion == "us-gov-east-1"
    error_message = "awsRegion comes from the provider's Region."
  }

  assert {
    condition     = jsondecode(aws_iam_role.cluster_autoscaler[0].assume_role_policy).Statement[0].Principal.Federated == "arn:aws-us-gov:iam::111122223333:oidc-provider/oidc.eks.us-gov-east-1.amazonaws.com/id/EXAMPLE"
    error_message = "The trust policy names the GovCloud OIDC provider."
  }

  assert {
    condition     = contains(keys(jsondecode(aws_iam_role.cluster_autoscaler[0].assume_role_policy).Statement[0].Condition.StringEquals), "oidc.eks.us-gov-east-1.amazonaws.com/id/EXAMPLE:sub")
    error_message = "The issuer is parsed out of a GovCloud provider ARN."
  }
}

run "defaults_give_one_floor_and_one_burst" {
  command = plan

  assert {
    condition     = aws_eks_node_group.floor["us-gov-east-1a"].scaling_config[0].max_size == 1 && aws_eks_node_group.burst["us-gov-east-1a"].scaling_config[0].max_size == 2
    error_message = "floor_size defaults to 1 and burst_max to 2."
  }
}
