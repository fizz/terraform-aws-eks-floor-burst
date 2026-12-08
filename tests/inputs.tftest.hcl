# The 1.1.0 inputs, each set and unset. Unset must plan exactly what 1.0.0 planned.
#
# disk_size, version and release_version are optional and computed. A plan leaves an
# attribute the module sends as null unknown, and an assert cannot read an unknown value,
# so the node group mock fills them during plan with sentinels. An attribute that comes out
# as the sentinel is one the module did not send.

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
      disk_size       = 0
      version         = "not-sent"
      release_version = "not-sent"
      resources = [{
        autoscaling_groups              = [{ name = "eks-mock-asg" }]
        remote_access_security_group_id = ""
      }]
    }
  }
}

mock_provider "helm" {}

# The provider computes resources.limits, so an unset limit is unknown at plan. Generated
# during plan, the mock fills it with an empty map instead.
mock_provider "kubernetes" {
  mock_resource "kubernetes_deployment_v1" {
    override_during = plan
  }
}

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

# --- defaults: the 1.0.0 plan ---

run "defaults_match_1_0_0" {
  command = plan

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : length(group.launch_template) == 0 && group.disk_size == 20],
      [for group in aws_eks_node_group.burst : length(group.launch_template) == 0 && group.disk_size == 20],
    ))
    error_message = "Without launch_template, no launch_template block and disk_size 20."
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : group.version == "not-sent" && group.release_version == "not-sent"],
      [for group in aws_eks_node_group.burst : group.version == "not-sent" && group.release_version == "not-sent"],
    ))
    error_message = "Null node_group_version and release_version are not sent."
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : group.update_config[0].max_unavailable == 1],
      [for group in aws_eks_node_group.burst : group.update_config[0].max_unavailable == 1],
    ))
    error_message = "update_config defaults to max_unavailable = 1."
  }

  assert {
    condition     = length(aws_iam_role_policy_attachment.node_additional) == 0 && length(aws_iam_role_policy_attachment.node) == 3
    error_message = "No additional policy attachments by default."
  }

  assert {
    condition = (
      aws_eks_node_group.floor["us-east-1a"].labels == tomap({ "example.com/capacity" = "floor" }) &&
      aws_eks_node_group.burst["us-east-1a"].labels == tomap({ "example.com/capacity" = "burst" })
    )
    error_message = "Without extra labels, each group carries only its capacity label."
  }

  assert {
    condition     = alltrue([for tag in aws_autoscaling_group_tag.burst : tag.tag[0].propagate_at_launch == false])
    error_message = "asg_tag_propagate_at_launch defaults to false, as in 1.0.0."
  }

  assert {
    condition     = length(kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context) == 0
    error_message = "No security context on the placeholder by default."
  }

  assert {
    condition     = length(kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].resources[0].limits) == 0
    error_message = "No limits on the placeholder by default."
  }
}

run "explicit_disk_size_without_template" {
  command = plan

  variables {
    disk_size = 50
  }

  assert {
    condition     = aws_eks_node_group.floor["us-east-1a"].disk_size == 50 && aws_eks_node_group.burst["us-east-1a"].disk_size == 50
    error_message = "disk_size reaches every group."
  }
}

# --- 1. launch_template ---

run "launch_template_on_every_group_and_no_disk_size" {
  command = plan

  variables {
    launch_template = { id = "lt-0123456789abcdef0", version = "3" }
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : one(group.launch_template).id == "lt-0123456789abcdef0" && one(group.launch_template).version == "3"],
      [for group in aws_eks_node_group.burst : one(group.launch_template).id == "lt-0123456789abcdef0" && one(group.launch_template).version == "3"],
    ))
    error_message = "Every floor and burst group gets the launch template."
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : group.disk_size == 0],
      [for group in aws_eks_node_group.burst : group.disk_size == 0],
    ))
    error_message = "With a launch template the module sends no disk_size."
  }
}

run "launch_template_with_disk_size_is_rejected" {
  command = plan

  variables {
    launch_template = { id = "lt-0123456789abcdef0", version = "3" }
    disk_size       = 50
  }

  # Both kinds: since 1.3.0 a burst-only module has no floor group to carry the check.
  expect_failures = [aws_eks_node_group.floor, aws_eks_node_group.burst]
}

run "launch_template_latest_is_rejected" {
  command = plan

  variables {
    launch_template = { id = "lt-0123456789abcdef0", version = "$Latest" }
  }

  expect_failures = [var.launch_template]
}

# --- 2. node_role_additional_policy_arns ---

run "additional_policies_attach_to_the_created_role" {
  command = plan

  variables {
    node_role_additional_policy_arns = [
      "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
      "arn:aws:iam::111122223333:policy/custom",
    ]
  }

  assert {
    condition = (
      length(aws_iam_role_policy_attachment.node_additional) == 2 &&
      aws_iam_role_policy_attachment.node_additional["0"].policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" &&
      aws_iam_role_policy_attachment.node_additional["1"].policy_arn == "arn:aws:iam::111122223333:policy/custom"
    )
    error_message = "Each additional ARN is attached to the node role."
  }

  assert {
    condition     = length(aws_iam_role_policy_attachment.node) == 3
    error_message = "The three managed policies stay attached."
  }
}

run "additional_policies_ignored_with_existing_role" {
  command = plan

  variables {
    node_role_arn                    = "arn:aws:iam::111122223333:role/existing-nodes"
    node_role_additional_policy_arns = ["arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"]
  }

  assert {
    condition     = length(aws_iam_role_policy_attachment.node_additional) == 0
    error_message = "With node_role_arn set, the module attaches nothing."
  }
}

# --- 3. update_config ---

run "update_config_percentage" {
  command = plan

  variables {
    update_config = { max_unavailable_percentage = 33 }
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : group.update_config[0].max_unavailable_percentage == 33],
      [for group in aws_eks_node_group.burst : group.update_config[0].max_unavailable_percentage == 33],
    ))
    error_message = "max_unavailable_percentage reaches every group."
  }
}

run "update_config_count" {
  command = plan

  variables {
    update_config = { max_unavailable = 2 }
  }

  assert {
    condition     = aws_eks_node_group.floor["us-east-1a"].update_config[0].max_unavailable == 2 && aws_eks_node_group.burst["us-east-1b"].update_config[0].max_unavailable == 2
    error_message = "max_unavailable reaches every group."
  }
}

run "update_config_both_is_rejected" {
  command = plan

  variables {
    update_config = { max_unavailable = 1, max_unavailable_percentage = 25 }
  }

  expect_failures = [var.update_config]
}

run "update_config_neither_is_rejected" {
  command = plan

  variables {
    update_config = {}
  }

  expect_failures = [var.update_config]
}

# --- 4. node_group_version and release_version ---

run "versions_reach_every_group" {
  command = plan

  variables {
    node_group_version = "1.33"
    release_version    = "1.33.0-20250101"
  }

  assert {
    condition = alltrue(concat(
      [for group in aws_eks_node_group.floor : group.version == "1.33" && group.release_version == "1.33.0-20250101"],
      [for group in aws_eks_node_group.burst : group.version == "1.33" && group.release_version == "1.33.0-20250101"],
    ))
    error_message = "node_group_version and release_version reach every group."
  }
}

# --- 5. floor_labels and burst_labels ---

run "group_labels_merge_and_capacity_wins" {
  command = plan

  variables {
    node_labels  = { team = "platform", tier = "shared" }
    floor_labels = { tier = "floor-tier", "example.com/capacity" = "burst" }
    burst_labels = { spot = "maybe", "example.com/capacity" = "floor" }
  }

  assert {
    condition = aws_eks_node_group.floor["us-east-1a"].labels == tomap({
      team                   = "platform"
      tier                   = "floor-tier"
      "example.com/capacity" = "floor"
    })
    error_message = "floor_labels merge over node_labels, and the capacity label wins."
  }

  assert {
    condition = aws_eks_node_group.burst["us-east-1a"].labels == tomap({
      team                   = "platform"
      tier                   = "shared"
      spot                   = "maybe"
      "example.com/capacity" = "burst"
    })
    error_message = "burst_labels merge over node_labels, stay off the floor, and the capacity label wins."
  }
}

# --- 6. headroom_security_context and headroom_memory_limit ---

run "headroom_security_context_and_limit" {
  command = plan

  variables {
    headroom_memory_limit = "512Mi"
    headroom_security_context = {
      allow_privilege_escalation = false
      read_only_root_filesystem  = true
      run_as_non_root            = true
      run_as_user                = 65535
      capabilities               = { drop = ["ALL"] }
      seccomp_profile            = { type = "RuntimeDefault" }
    }
  }

  assert {
    condition = (
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].allow_privilege_escalation == false &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].read_only_root_filesystem == true &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].run_as_non_root == true &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].run_as_user == "65535" &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].capabilities[0].drop == tolist(["ALL"]) &&
      kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].security_context[0].seccomp_profile[0].type == "RuntimeDefault"
    )
    error_message = "The security context reaches the placeholder container."
  }

  assert {
    condition     = kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].resources[0].limits == tomap({ memory = "512Mi" })
    error_message = "headroom_memory_limit sets a memory limit and nothing else."
  }

  assert {
    condition     = kubernetes_deployment_v1.headroom[0].spec[0].template[0].spec[0].container[0].resources[0].requests == tomap({ cpu = "500m", memory = "512Mi" })
    error_message = "Requests are unchanged."
  }
}

run "headroom_bad_seccomp_type_is_rejected" {
  command = plan

  variables {
    headroom_security_context = { seccomp_profile = { type = "runtime/default" } }
  }

  expect_failures = [var.headroom_security_context]
}

# --- 7. asg_tag_propagate_at_launch ---

run "asg_tags_propagate_when_asked" {
  command = plan

  variables {
    asg_tag_propagate_at_launch = true
  }

  assert {
    condition     = length(aws_autoscaling_group_tag.burst) == 8 && alltrue([for tag in aws_autoscaling_group_tag.burst : tag.tag[0].propagate_at_launch == true])
    error_message = "asg_tag_propagate_at_launch = true reaches every burst ASG tag."
  }
}
