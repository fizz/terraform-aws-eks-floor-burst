# 1.3.0: burst_taint, burst-only groups beside an existing autoscaler, optional OIDC.

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_resource "aws_iam_role" {
    override_during = plan
    defaults = {
      arn = "arn:aws:iam::111122223333:role/test"
    }
  }

  mock_resource "aws_eks_node_group" {
    override_during = plan
    defaults = {
      resources = [{
        autoscaling_groups              = [{ name = "eks-mock-asg" }]
        remote_access_security_group_id = ""
      }]
    }
  }
}

mock_provider "helm" {}

mock_provider "kubernetes" {
  mock_resource "kubernetes_deployment_v1" {
    override_during = plan
  }
}

variables {
  cluster_name   = "demo"
  name           = "demo-pipe-small"
  instance_types = ["m5.xlarge", "m6i.xlarge"]
  label_prefix   = "example.com"
  node_role_arn  = "arn:aws:iam::111122223333:role/nodes"

  burst_capacity_type       = "SPOT"
  enable_cluster_autoscaler = false
  enable_headroom           = false

  burst_labels = { pipelinejobloadtype = "small" }
  burst_taint  = { key = "ispipelinejob", value = "true" }

  zones = {
    "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 0, burst_max = 2 }
    "us-east-1b" = { subnet_ids = ["subnet-b"], floor_size = 0, burst_max = 2 }
  }
}

run "burst_only_plans_two_burst_groups_and_nothing_else" {
  command = plan

  assert {
    condition     = length(aws_eks_node_group.floor) == 0 && length(aws_eks_node_group.burst) == 2
    error_message = "floor_size = 0 everywhere creates only burst groups."
  }

  assert {
    condition = (
      length(aws_iam_role.cluster_autoscaler) == 0 &&
      length(helm_release.cluster_autoscaler) == 0 &&
      length(kubernetes_deployment_v1.headroom) == 0
    )
    error_message = "No autoscaler, IRSA role or placeholder when both are off."
  }
}

run "burst_taint_replaces_the_capacity_taint" {
  command = plan

  assert {
    condition = alltrue([for group in aws_eks_node_group.burst :
      one(group.taint).key == "ispipelinejob" && one(group.taint).value == "true" && one(group.taint).effect == "NO_SCHEDULE"
    ])
    error_message = "Burst groups carry burst_taint, with the effect in the node group API spelling."
  }

  assert {
    condition     = aws_autoscaling_group_tag.burst["us-east-1a|k8s.io/cluster-autoscaler/node-template/taint/ispipelinejob"].tag[0].value == "true:NoSchedule"
    error_message = "The taint template tag follows burst_taint."
  }

  assert {
    condition     = aws_eks_node_group.burst["us-east-1a"].labels["example.com/capacity"] == "burst"
    error_message = "The capacity label stays when the taint is replaced."
  }
}

run "every_burst_label_gets_a_template_tag" {
  command = plan

  assert {
    condition = (
      aws_autoscaling_group_tag.burst["us-east-1b|k8s.io/cluster-autoscaler/node-template/label/pipelinejobloadtype"].tag[0].value == "small" &&
      aws_autoscaling_group_tag.burst["us-east-1b|k8s.io/cluster-autoscaler/node-template/label/example.com/capacity"].tag[0].value == "burst"
    )
    error_message = "burst_labels and the capacity label each get a node-template tag."
  }

  assert {
    condition     = length(aws_autoscaling_group_tag.burst) == 10
    error_message = "Five tags per zone: two discovery, one taint template, two label templates."
  }
}

run "autoscaler_without_floor_is_rejected" {
  command = plan

  variables {
    enable_cluster_autoscaler    = true
    cluster_autoscaler_image_tag = "v1.35.0"
    oidc_provider_arn            = "arn:aws:iam::111122223333:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/EXAMPLE"
  }

  expect_failures = [aws_iam_role.cluster_autoscaler]
}

run "autoscaler_without_oidc_is_rejected" {
  command = plan

  variables {
    enable_cluster_autoscaler    = true
    cluster_autoscaler_image_tag = "v1.35.0"
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 1, burst_max = 2 }
    }
  }

  expect_failures = [aws_iam_role.cluster_autoscaler]
}

run "autoscaler_without_image_tag_is_rejected" {
  command = plan

  variables {
    enable_cluster_autoscaler = true
    oidc_provider_arn         = "arn:aws:iam::111122223333:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/EXAMPLE"
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 1, burst_max = 2 }
    }
  }

  expect_failures = [helm_release.cluster_autoscaler]
}

run "headroom_without_floor_is_rejected" {
  command = plan

  variables {
    enable_headroom = true
  }

  expect_failures = [kubernetes_deployment_v1.headroom]
}

run "no_groups_at_all_is_rejected" {
  command = plan

  variables {
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 0, burst_max = 0 }
    }
  }

  expect_failures = [var.zones]
}

run "bad_taint_effect_is_rejected" {
  command = plan

  variables {
    burst_taint = { key = "ispipelinejob", value = "true", effect = "NO_SCHEDULE" }
  }

  expect_failures = [var.burst_taint]
}
