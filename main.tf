data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  name      = coalesce(var.name, var.cluster_name)
  partition = data.aws_partition.current.partition

  # One key for both: the node label says which kind of capacity a node is, and burst nodes
  # carry a taint under the same key with the same value.
  capacity_label_key = "${var.label_prefix}/capacity"
  burst_taint = {
    key    = local.capacity_label_key
    value  = "burst"
    effect = "NoSchedule"
  }

  floor_zones = { for zone, cfg in var.zones : zone => cfg if cfg.floor_size > 0 }
  burst_zones = { for zone, cfg in var.zones : zone => cfg if cfg.burst_max > 0 }

  node_role_arn = var.node_role_arn != null ? var.node_role_arn : aws_iam_role.node[0].arn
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

# --- floor: always on, untainted, one group per zone ---

resource "aws_eks_node_group" "floor" {
  for_each = local.floor_zones

  cluster_name    = var.cluster_name
  node_group_name = "${local.name}-floor-${each.key}"
  node_role_arn   = local.node_role_arn
  subnet_ids      = each.value.subnet_ids
  instance_types  = var.instance_types
  ami_type        = var.ami_type
  capacity_type   = "ON_DEMAND"
  disk_size       = var.disk_size

  scaling_config {
    min_size     = each.value.floor_size
    max_size     = each.value.floor_size
    desired_size = each.value.floor_size
  }

  update_config {
    max_unavailable = 1
  }

  labels = merge(var.node_labels, {
    (local.capacity_label_key) = "floor"
  })

  tags = var.tags

  # Desired is ignored on the floor too. A park tool sets it to 0, and an apply during the
  # park must not wake the nodes. The cost: raising floor_size needs desired raised first,
  # because the node group API rejects min > desired. See "Lessons" in the README.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  depends_on = [aws_iam_role_policy_attachment.node]
}

# --- burst: idle nodes still bill, so this group is tainted and the autoscaler sets its size, adding nodes for unschedulable Pending pods ---

resource "aws_eks_node_group" "burst" {
  for_each = local.burst_zones

  cluster_name    = var.cluster_name
  node_group_name = "${local.name}-burst-${each.key}"
  node_role_arn   = local.node_role_arn
  subnet_ids      = each.value.subnet_ids
  instance_types  = coalesce(var.burst_instance_types, var.instance_types)
  ami_type        = var.ami_type
  capacity_type   = var.burst_capacity_type
  disk_size       = var.disk_size

  scaling_config {
    min_size     = 0
    max_size     = each.value.burst_max
    desired_size = 0
  }

  update_config {
    max_unavailable = 1
  }

  labels = merge(var.node_labels, {
    (local.capacity_label_key) = "burst"
  })

  taint {
    key    = local.burst_taint.key
    value  = local.burst_taint.value
    effect = "NO_SCHEDULE"
  }

  tags = var.tags

  # The autoscaler owns desired. Without this every apply would scale the burst pool back to
  # 0 under running pods.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  depends_on = [aws_iam_role_policy_attachment.node]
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
# tolerating the burst taint fits there, or that a pod without the toleration does not.

locals {
  burst_asg_tags = merge([
    for zone in keys(local.burst_zones) : {
      for key, value in {
        "k8s.io/cluster-autoscaler/enabled"                                         = "true"
        "k8s.io/cluster-autoscaler/${var.cluster_name}"                             = "owned"
        "k8s.io/cluster-autoscaler/node-template/label/${local.capacity_label_key}" = "burst"
        "k8s.io/cluster-autoscaler/node-template/taint/${local.burst_taint.key}"    = "${local.burst_taint.value}:${local.burst_taint.effect}"
      } : "${zone}|${key}" => { zone = zone, key = key, value = value }
    }
  ]...)
}

resource "aws_autoscaling_group_tag" "burst" {
  for_each = local.burst_asg_tags

  autoscaling_group_name = aws_eks_node_group.burst[each.value.zone].resources[0].autoscaling_groups[0].name

  tag {
    key                 = each.value.key
    value               = each.value.value
    propagate_at_launch = false
  }
}
