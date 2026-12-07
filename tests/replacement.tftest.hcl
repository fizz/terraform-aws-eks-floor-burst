# A change that replaces a node group must also change its name, or create_before_destroy
# cannot create the new group beside the old one (EKS rejects a second group with the same
# name). A change EKS makes in place must keep the name, or every such change replaces nodes.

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

  launch_template = { id = "lt-0123456789abcdef0", version = "3" }

  zones = {
    "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 1, burst_max = 3 }
  }
}

run "baseline" {
  command = plan

  assert {
    condition     = can(regex("^demo-floor-us-east-1a-[0-9a-f]{8}$", output.floor_node_group_names["us-east-1a"]))
    error_message = "A floor group is named <name>-floor-<zone>-<8 hex characters>."
  }

  assert {
    condition     = can(regex("^demo-burst-us-east-1a-[0-9a-f]{8}$", output.burst_node_group_names["us-east-1a"]))
    error_message = "A burst group is named <name>-burst-<zone>-<8 hex characters>."
  }
}

run "instance_type_change_renames_both_groups" {
  command = plan

  variables {
    instance_types = ["t3.xlarge"]
  }

  assert {
    condition     = output.floor_node_group_names["us-east-1a"] != run.baseline.floor_node_group_names["us-east-1a"]
    error_message = "An instance type change replaces the floor group, so its name must change."
  }

  assert {
    condition     = output.burst_node_group_names["us-east-1a"] != run.baseline.burst_node_group_names["us-east-1a"]
    error_message = "An instance type change replaces the burst group, so its name must change."
  }
}

run "burst_instance_types_rename_only_burst" {
  command = plan

  variables {
    burst_instance_types = ["t3.2xlarge"]
  }

  assert {
    condition     = output.floor_node_group_names["us-east-1a"] == run.baseline.floor_node_group_names["us-east-1a"]
    error_message = "burst_instance_types does not touch the floor group."
  }

  assert {
    condition     = output.burst_node_group_names["us-east-1a"] != run.baseline.burst_node_group_names["us-east-1a"]
    error_message = "burst_instance_types replaces the burst group, so its name must change."
  }
}

run "launch_template_id_change_renames" {
  command = plan

  variables {
    launch_template = { id = "lt-0fedcba9876543210", version = "3" }
  }

  assert {
    condition     = output.floor_node_group_names["us-east-1a"] != run.baseline.floor_node_group_names["us-east-1a"]
    error_message = "A new launch template ID replaces the group, so its name must change."
  }
}

run "subnet_change_renames" {
  command = plan

  variables {
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a", "subnet-a2"], floor_size = 1, burst_max = 3 }
    }
  }

  assert {
    condition     = output.floor_node_group_names["us-east-1a"] != run.baseline.floor_node_group_names["us-east-1a"]
    error_message = "A subnet change replaces the group, so its name must change."
  }
}

run "in_place_changes_keep_names" {
  command = plan

  variables {
    launch_template = { id = "lt-0123456789abcdef0", version = "4" }
    floor_labels    = { team = "platform" }
    burst_labels    = { team = "platform" }
    update_config   = { max_unavailable = 2 }
    zones = {
      "us-east-1a" = { subnet_ids = ["subnet-a"], floor_size = 2, burst_max = 5 }
    }
  }

  assert {
    condition     = output.floor_node_group_names["us-east-1a"] == run.baseline.floor_node_group_names["us-east-1a"]
    error_message = "Launch template version, labels, update_config and sizes change in place; the floor name must not change."
  }

  assert {
    condition     = output.burst_node_group_names["us-east-1a"] == run.baseline.burst_node_group_names["us-east-1a"]
    error_message = "Launch template version, labels, update_config and sizes change in place; the burst name must not change."
  }
}

run "name_longer_than_63_fails" {
  command = plan

  variables {
    # 42 characters: the IAM role names still fit in 64, the group names come to 68.
    cluster_name = "a-cluster-name-of-forty-two-characters-xyz"
  }

  expect_failures = [aws_eks_node_group.floor, aws_eks_node_group.burst]
}
