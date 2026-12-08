data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  name      = coalesce(var.name, var.cluster_name)
  partition = data.aws_partition.current.partition

  # By default one key does both jobs: the node label says which kind of capacity a node is,
  # and burst nodes carry a taint under the same key with the same value. burst_taint replaces
  # the taint only; the capacity label stays.
  capacity_label_key = "${var.label_prefix}/capacity"
  burst_taint = var.burst_taint != null ? var.burst_taint : {
    key    = local.capacity_label_key
    value  = "burst"
    effect = "NoSchedule"
  }
  # The node group API spells taint effects in upper snake case.
  node_group_taint_effect = {
    NoSchedule       = "NO_SCHEDULE"
    PreferNoSchedule = "PREFER_NO_SCHEDULE"
    NoExecute        = "NO_EXECUTE"
  }[local.burst_taint.effect]

  # The autoscaler and the placeholder are pinned to floor nodes.
  floor_node_count = sum([for zone in values(var.zones) : zone.floor_size])

  floor_zones = { for zone, cfg in var.zones : zone => cfg if cfg.floor_size > 0 }
  burst_zones = { for zone, cfg in var.zones : zone => cfg if cfg.burst_max > 0 }

  node_role_arn = var.node_role_arn != null ? var.node_role_arn : aws_iam_role.node[0].arn

  # The node group API rejects disk_size alongside a launch template; the volume size then
  # comes from the template's block device mappings.
  disk_size = var.launch_template == null ? coalesce(var.disk_size, 20) : null

  # The capacity label is merged last, so floor_labels and burst_labels cannot override it.
  floor_labels = merge(var.node_labels, var.floor_labels, {
    (local.capacity_label_key) = "floor"
  })
  burst_labels = merge(var.node_labels, var.burst_labels, {
    (local.capacity_label_key) = "burst"
  })

  # A change to any of these replaces a node group. The group name ends in a hash of them, so a
  # replacement gets a new name and create_before_destroy can bring the new group up before the
  # old one drains. A fixed name would force destroy-first: EKS rejects two groups with one name.
  # node_group_name_prefix does not fit: the provider caps the prefix at 37 characters, and
  # "<cluster>-floor-<zone>-" is longer for many GovCloud clusters.
  launch_template_id = var.launch_template == null ? "" : var.launch_template.id
  floor_names = { for zone, cfg in local.floor_zones : zone => "${local.name}-floor-${zone}-${substr(sha1(jsonencode({
    instance_types     = var.instance_types
    ami_type           = var.ami_type
    capacity_type      = "ON_DEMAND"
    disk_size          = local.disk_size
    subnet_ids         = sort(cfg.subnet_ids)
    node_role_arn      = local.node_role_arn
    launch_template_id = local.launch_template_id
  })), 0, 8)}" }
  burst_names = { for zone, cfg in local.burst_zones : zone => "${local.name}-burst-${zone}-${substr(sha1(jsonencode({
    instance_types     = coalesce(var.burst_instance_types, var.instance_types)
    ami_type           = var.ami_type
    capacity_type      = var.burst_capacity_type
    disk_size          = local.disk_size
    subnet_ids         = sort(cfg.subnet_ids)
    node_role_arn      = local.node_role_arn
    launch_template_id = local.launch_template_id
  })), 0, 8)}" }
}

# --- node role ---

resource "aws_iam_role" "node" {
  count = var.node_role_arn == null ? 1 : 0

  name = "${local.name}-floor-burst-node"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = var.node_role_arn == null ? toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryReadOnly",
  ]) : toset([])

  role       = aws_iam_role.node[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/${each.key}"
}

# Keyed by list position, not by ARN, so a policy created in the same apply (ARN unknown at
# plan) still works. The cost: removing an entry re-attaches every entry after it.
resource "aws_iam_role_policy_attachment" "node_additional" {
  for_each = var.node_role_arn == null ? {
    for position, policy_arn in var.node_role_additional_policy_arns : tostring(position) => policy_arn
  } : {}

  role       = aws_iam_role.node[0].name
  policy_arn = each.value
}

# --- floor: always on, untainted, one group per zone ---

resource "aws_eks_node_group" "floor" {
  for_each = local.floor_zones

  cluster_name    = var.cluster_name
  node_group_name = local.floor_names[each.key]
  node_role_arn   = local.node_role_arn
  subnet_ids      = each.value.subnet_ids
  instance_types  = var.instance_types
  ami_type        = var.ami_type
  capacity_type   = "ON_DEMAND"
  disk_size       = local.disk_size
  version         = var.node_group_version
  release_version = var.release_version

  dynamic "launch_template" {
    for_each = var.launch_template == null ? [] : [var.launch_template]
    content {
      id      = launch_template.value.id
      version = launch_template.value.version
    }
  }

  scaling_config {
    min_size     = each.value.floor_size
    max_size     = each.value.floor_size
    desired_size = each.value.floor_size
  }

  update_config {
    max_unavailable            = var.update_config.max_unavailable
    max_unavailable_percentage = var.update_config.max_unavailable_percentage
  }

  labels = local.floor_labels

  tags = var.tags

  # Desired is ignored on the floor too. A park tool sets it to 0, and an apply during the
  # park must not wake the nodes. The cost: raising floor_size needs desired raised first,
  # because the node group API rejects min > desired. See "Lessons" in the README.
  # create_before_destroy: a replacement brings the new group up first, then EKS drains the old
  # one, so the floor never drops to zero nodes.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [scaling_config[0].desired_size]

    # Checked on the burst groups too: a burst-only module has no floor group.
    precondition {
      condition     = var.launch_template == null || var.disk_size == null
      error_message = "disk_size cannot be set with launch_template: the node group API rejects it. Set the volume size in the launch template's block device mappings."
    }

    precondition {
      condition     = length(local.floor_names[each.key]) <= 63
      error_message = "Node group name ${local.floor_names[each.key]} is longer than the 63 characters EKS allows. Set a shorter name."
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_iam_role_policy_attachment.node_additional,
  ]
}

# --- burst: idle nodes still bill, so this group is tainted and the autoscaler sets its size, adding nodes for unschedulable Pending pods ---

resource "aws_eks_node_group" "burst" {
  for_each = local.burst_zones

  cluster_name    = var.cluster_name
  node_group_name = local.burst_names[each.key]
  node_role_arn   = local.node_role_arn
  subnet_ids      = each.value.subnet_ids
  instance_types  = coalesce(var.burst_instance_types, var.instance_types)
  ami_type        = var.ami_type
  capacity_type   = var.burst_capacity_type
  disk_size       = local.disk_size
  version         = var.node_group_version
  release_version = var.release_version

  dynamic "launch_template" {
    for_each = var.launch_template == null ? [] : [var.launch_template]
    content {
      id      = launch_template.value.id
      version = launch_template.value.version
    }
  }

  scaling_config {
    min_size     = 0
    max_size     = each.value.burst_max
    desired_size = 0
  }

  update_config {
    max_unavailable            = var.update_config.max_unavailable
    max_unavailable_percentage = var.update_config.max_unavailable_percentage
  }

  labels = local.burst_labels

  taint {
    key    = local.burst_taint.key
    value  = local.burst_taint.value
    effect = local.node_group_taint_effect
  }

  tags = var.tags

  # The autoscaler owns desired. Without this every apply would scale the burst pool back to
  # 0 under running pods. create_before_destroy, as on the floor.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [scaling_config[0].desired_size]

    precondition {
      condition     = var.launch_template == null || var.disk_size == null
      error_message = "disk_size cannot be set with launch_template: the node group API rejects it. Set the volume size in the launch template's block device mappings."
    }

    precondition {
      condition     = length(local.burst_names[each.key]) <= 63
      error_message = "Node group name ${local.burst_names[each.key]} is longer than the 63 characters EKS allows. Set a shorter name."
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_iam_role_policy_attachment.node_additional,
  ]
}

# --- ASG tags for the autoscaler ---
#
# Tags on aws_eks_node_group land on the node group object, not on the Auto Scaling group
# EKS creates for it, and the autoscaler reads the Auto Scaling group. So the tags go on the
# group directly.
#
# The two discovery tags are what the autoscaler's auto-discovery matches, and the
# <cluster> = owned tag is what its IAM policy conditions writes on. They are managed here,
# not left to whatever created the group, so they come back on the next apply if removed.
#
# The node-template tags tell the autoscaler what a burst node will look like while the group
# is at 0 and there is no node to read. Without the taint template, it cannot tell that a pod
# tolerating the burst taint fits there, or that a pod without the toleration does not. Every
# burst label gets a template tag, so a pod that selects one of them (a nodeSelector on
# burst_labels) is matched to the group while it is at 0, whether or not the autoscaler's role
# may call eks:DescribeNodegroup.

locals {
  burst_asg_tags = merge([
    for zone in keys(local.burst_zones) : {
      for key, value in merge(
        {
          for label_key, label_value in local.burst_labels :
          "k8s.io/cluster-autoscaler/node-template/label/${label_key}" => label_value
        },
        {
          "k8s.io/cluster-autoscaler/enabled"                                      = "true"
          "k8s.io/cluster-autoscaler/${var.cluster_name}"                          = "owned"
          "k8s.io/cluster-autoscaler/node-template/taint/${local.burst_taint.key}" = "${local.burst_taint.value}:${local.burst_taint.effect}"
        },
      ) : "${zone}|${key}" => { zone = zone, key = key, value = value }
    }
  ]...)
}

resource "aws_autoscaling_group_tag" "burst" {
  for_each = local.burst_asg_tags

  autoscaling_group_name = aws_eks_node_group.burst[each.value.zone].resources[0].autoscaling_groups[0].name

  tag {
    key   = each.value.key
    value = each.value.value
    # The autoscaler reads ASG tags only, so propagation is irrelevant to it, but Terraform diffs it: match whatever re-adds the tag (false keeps v1.0.0 state).
    propagate_at_launch = var.asg_tag_propagate_at_launch
  }

  # Not create_before_destroy. Terraform orders dependencies per resource, not per instance, so
  # with it a plan that replaces one zone's burst group and removes another's has a cycle. The
  # cost: an old burst group loses its tags shortly before it is deleted.
}
