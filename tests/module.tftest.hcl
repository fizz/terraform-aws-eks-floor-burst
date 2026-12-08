# Plan-level checks with mocked providers: no credentials, no cluster.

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
}

mock_provider "helm" {}
mock_provider "kubernetes" {}

variables {
  cluster_name      = "demo"
  oidc_provider_arn = "arn:aws:iam::111122223333:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/EXAMPLE"
  instance_types    = ["t3.large"]
  label_prefix      = "example.com"

  cluster_autoscaler_image_tag = "v1.33.0"

  zones = {
    "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 1, burst_max = 3 }
    "us-east-1b" = { subnet_ids = ["subnet-b"], floor_size = 1, burst_max = 3 }
  }
}

run "one_floor_and_one_burst_group_per_zone" {
  command = plan

  assert {
    condition     = toset(keys(aws_eks_node_group.floor)) == toset(["us-east-1a", "us-east-1b"])
    error_message = "Each zone gets its own floor group."
  }

  assert {
    condition     = toset(keys(aws_eks_node_group.burst)) == toset(["us-east-1a", "us-east-1b"])
    error_message = "Each zone gets its own burst group."
  }

  assert {
    condition     = aws_eks_node_group.burst["us-east-1a"].subnet_ids == toset(["subnet-a"])
    error_message = "A zone's group uses only that zone's subnets."
  }
}

run "floor_is_fixed_and_burst_starts_at_zero" {
  command = plan

  assert {
    condition = alltrue([for group in aws_eks_node_group.floor :
      group.scaling_config[0].min_size == 1 &&
      group.scaling_config[0].max_size == 1 &&
    group.scaling_config[0].desired_size == 1])
    error_message = "Floor groups have min = max = desired = floor_size."
  }

  assert {
    condition = alltrue([for group in aws_eks_node_group.burst :
      group.scaling_config[0].min_size == 0 &&
      group.scaling_config[0].max_size == 3 &&
    group.scaling_config[0].desired_size == 0])
    error_message = "Burst groups have min 0, desired 0, max = burst_max."
  }
}

run "taint_and_burst_label_only_on_burst" {
  command = plan

  assert {
    condition = alltrue([for group in aws_eks_node_group.burst :
      length(group.taint) == 1 &&
      one(group.taint).key == "example.com/capacity" &&
      one(group.taint).value == "burst" &&
    one(group.taint).effect == "NO_SCHEDULE"])
    error_message = "Burst groups carry exactly the burst taint."
  }

  assert {
    condition     = alltrue([for group in aws_eks_node_group.floor : length(group.taint) == 0])
    error_message = "Floor groups are untainted."
  }

  assert {
    condition     = alltrue([for group in aws_eks_node_group.burst : group.labels["example.com/capacity"] == "burst"])
    error_message = "Burst nodes are labelled capacity=burst."
  }

  assert {
    condition     = alltrue([for group in aws_eks_node_group.floor : group.labels["example.com/capacity"] == "floor"])
    error_message = "Floor nodes are labelled capacity=floor."
  }
}

run "label_prefix_is_configurable" {
  command = plan

  variables {
    label_prefix = "example.com"
  }

  assert {
    condition     = one(aws_eks_node_group.burst["us-east-1a"].taint).key == "example.com/capacity"
    error_message = "The taint key follows label_prefix."
  }

  assert {
    condition     = output.burst_toleration.key == "example.com/capacity"
    error_message = "The toleration output follows label_prefix."
  }
}

# A plan cannot show ignore_changes, so this reads the source. Both groups must ignore desired:
# the autoscaler owns it on burst, and a park tool owns it on the floor.
run "desired_size_is_ignored_on_both_pools" {
  command = plan

  assert {
    condition     = length(regexall("ignore_changes +=  *\\[scaling_config\\[0\\]\\.desired_size\\]", file("${path.module}/main.tf"))) == 2
    error_message = "Both node group resources must ignore scaling_config[0].desired_size."
  }
}

run "node_groups_are_create_before_destroy" {
  command = plan

  # A plan for an instance type change then reads +/-, with the new group up before the old one
  # drains. Only the two node groups: on the ASG tags it causes a cycle (see main.tf).
  assert {
    condition     = length(regexall("create_before_destroy += *true", file("${path.module}/main.tf"))) == 2
    error_message = "aws_eks_node_group.floor and aws_eks_node_group.burst must be create_before_destroy, and nothing else."
  }
}

run "zero_sizes_create_no_group" {
  command = plan

  variables {
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 2, burst_max = 0 }
      "us-east-1b" = { subnet_ids = ["subnet-b"], floor_size = 0, burst_max = 4 }
    }
  }

  assert {
    condition     = keys(aws_eks_node_group.floor) == ["us-east-1a"] && keys(aws_eks_node_group.burst) == ["us-east-1b"]
    error_message = "A zone with floor_size 0 or burst_max 0 gets no group of that kind; EKS rejects max 0."
  }
}

# With the autoscaler and the placeholder on (the defaults), a floor is still required. Since
# 1.3.0 the check sits on those two resources; burst_only.tftest.hcl covers the burst-only case.
run "no_floor_anywhere_is_rejected" {
  command = plan

  variables {
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 0, burst_max = 3 }
    }
  }

  expect_failures = [aws_iam_role.cluster_autoscaler, kubernetes_deployment_v1.headroom]
}

run "burst_asgs_get_discovery_and_template_tags" {
  command = plan

  assert {
    condition     = length(aws_autoscaling_group_tag.burst) == 8
    error_message = "Four tags on each of two burst groups."
  }

  assert {
    condition     = aws_autoscaling_group_tag.burst["us-east-1a|k8s.io/cluster-autoscaler/demo"].tag[0].value == "owned"
    error_message = "The cluster tag must be 'owned' to match the IAM write condition."
  }

  assert {
    condition     = aws_autoscaling_group_tag.burst["us-east-1a|k8s.io/cluster-autoscaler/node-template/taint/example.com/capacity"].tag[0].value == "burst:NoSchedule"
    error_message = "The taint template lets the autoscaler scale a tainted group from zero."
  }
}

run "placeholder_prefers_not_burst_and_tolerates_burst_only" {
  command = plan

  assert {
    condition     = length(kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].affinity[0].node_affinity[0].required_during_scheduling_ignored_during_execution) == 0
    error_message = "The placeholder's node affinity must be preferred, never required."
  }

  assert {
    condition = (
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].affinity[0].node_affinity[0].preferred_during_scheduling_ignored_during_execution[0].weight == 100 &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].affinity[0].node_affinity[0].preferred_during_scheduling_ignored_during_execution[0].preference[0].match_expressions[0].key == "example.com/capacity" &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].affinity[0].node_affinity[0].preferred_during_scheduling_ignored_during_execution[0].preference[0].match_expressions[0].operator == "NotIn" &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].affinity[0].node_affinity[0].preferred_during_scheduling_ignored_during_execution[0].preference[0].match_expressions[0].values == toset(["burst"])
    )
    error_message = "The placeholder prefers capacity NotIn [burst] at weight 100."
  }

  assert {
    condition = (
      length(kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].toleration) == 1 &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].toleration[0].key == "example.com/capacity" &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].toleration[0].operator == "Equal" &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].toleration[0].value == "burst"
    )
    error_message = "The placeholder tolerates exactly one taint, the burst taint."
  }

  assert {
    condition     = kubernetes_priority_class_v1.headroom[0].value == -1 && kubernetes_priority_class_v1.headroom[0].preemption_policy == "Never"
    error_message = "Placeholder priority is -1 (above the expendable cutoff) and never preempts."
  }

  assert {
    condition     = kubernetes_deployment_v1.headroom[0].wait_for_rollout == false
    error_message = "A Pending placeholder is normal; the apply must not wait for it."
  }
}

run "headroom_off_creates_nothing" {
  command = plan

  variables {
    enable_headroom = false
  }

  assert {
    condition     = length(kubernetes_deployment_v1.headroom) == 0 && length(kubernetes_priority_class_v1.headroom) == 0
    error_message = "enable_headroom = false creates no placeholder and no PriorityClass."
  }
}

run "autoscaler_args_and_values" {
  command = plan

  assert {
    condition = yamldecode(helm_release.cluster_autoscaler[0].values[0]).extraArgs == {
      "skip-nodes-with-local-storage" = "false"
      "skip-nodes-with-system-pods"   = "false"
      "balance-similar-node-groups"   = "true"
      "expander"                      = "least-waste"
    }
    error_message = "The autoscaler gets the module's flags."
  }

  assert {
    condition = (
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).autoDiscovery.clusterName == "demo" &&
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).awsRegion == "us-east-1" &&
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).image.tag == "v1.33.0" &&
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).nodeSelector["example.com/capacity"] == "floor"
    )
    error_message = "Auto-discovery, Region, image tag and the floor nodeSelector are set."
  }
}

run "autoscaler_args_are_overridable" {
  command = plan

  variables {
    cluster_autoscaler_extra_args = {
      "scale-down-unneeded-time" = "30m"
      "scan-interval"            = "20s"
    }
  }

  assert {
    condition = (
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).extraArgs["scale-down-unneeded-time"] == "30m" &&
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).extraArgs["scan-interval"] == "20s" &&
      yamldecode(helm_release.cluster_autoscaler[0].values[0]).extraArgs["expander"] == "least-waste"
    )
    error_message = "extra_args override by key and keep the other defaults."
  }
}

run "autoscaler_iam_is_scoped" {
  command = plan

  assert {
    condition     = jsondecode(aws_iam_role_policy.cluster_autoscaler[0].policy).Statement[1].Condition.StringEquals["aws:ResourceTag/k8s.io/cluster-autoscaler/demo"] == "owned"
    error_message = "Scaling writes are conditioned on the cluster's owned tag."
  }

  assert {
    condition     = jsondecode(aws_iam_role.cluster_autoscaler[0].assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.us-east-1.amazonaws.com/id/EXAMPLE:sub"] == "system:serviceaccount:kube-system:cluster-autoscaler"
    error_message = "The trust policy is scoped to the autoscaler's service account."
  }
}

run "autoscaler_off_creates_nothing" {
  command = plan

  variables {
    enable_cluster_autoscaler = false
  }

  assert {
    condition     = length(helm_release.cluster_autoscaler) == 0 && length(aws_iam_role.cluster_autoscaler) == 0
    error_message = "enable_cluster_autoscaler = false creates no release and no role."
  }
}

run "existing_node_role_creates_no_role" {
  command = plan

  variables {
    node_role_arn = "arn:aws:iam::111122223333:role/existing-nodes"
  }

  assert {
    condition     = length(aws_iam_role.node) == 0 && length(aws_iam_role_policy_attachment.node) == 0
    error_message = "Passing node_role_arn creates no node role."
  }

  assert {
    condition     = aws_eks_node_group.floor["us-east-1a"].node_role_arn == "arn:aws:iam::111122223333:role/existing-nodes"
    error_message = "Node groups use the role passed in."
  }
}
