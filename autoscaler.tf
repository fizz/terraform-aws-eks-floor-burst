locals {
  # arn:<partition>:iam::<account>:oidc-provider/<issuer host and path>
  oidc_issuer = element(split(":oidc-provider/", var.oidc_provider_arn), 1)

  # Every flag here differs from the autoscaler's default for a reason tied to scale-to-zero.
  # cluster_autoscaler_extra_args overrides any of them by key.
  cluster_autoscaler_default_args = {
    # How long a node must sit unneeded before it is removed (default 10m). It has to outlast
    # the workload's own wind-down: KEDA waits its cooldownPeriod (300s by default) before it
    # scales to zero, and the HPA under it waits its 300s stabilization window before it
    # removes replicas. A shorter time removes the node while the pods on it are still
    # deciding, and a workload that wakes again soon after idling pays for a new node.
    "scale-down-unneeded-time" = "20m"

    # How long after a scale-up before scale-down is considered at all (default 10m). A new
    # burst node is empty until its pods pull images and start; this keeps the autoscaler from
    # reading that gap as "unneeded".
    "scale-down-delay-after-add" = "15m"

    # The default (true) never removes a node that runs a pod with an emptyDir or hostPath
    # volume. Nearly every pod mounts an emptyDir, so with the default a burst node, once
    # started, would never go back to zero. Mark pods whose local data matters with
    # cluster-autoscaler.kubernetes.io/safe-to-evict: "false" instead.
    "skip-nodes-with-local-storage" = "false"

    # The default (true) never removes a node that runs a non-DaemonSet pod from kube-system.
    # The headroom placeholder lives in kube-system, and so do add-ons that tolerate taints
    # broadly. With the default, any of them landing on a burst node pins it forever.
    "skip-nodes-with-system-pods" = "false"

    # Burst groups are one per zone and otherwise identical. Balancing grows them evenly, so a
    # burst of pods spreads across zones instead of piling into whichever group sorts first.
    "balance-similar-node-groups" = "true"

    # Pick the group that leaves the least idle CPU and memory after the scale-up (default
    # random). With one instance type per pool this mostly breaks ties sensibly; with mixed
    # burst_instance_types it stops a small pod starting the largest node.
    "expander" = "least-waste"

    # How long to wait for a requested node to register before giving up on that group
    # (default 15m). When a zone is out of the instance type, or a node fails to join, 15
    # minutes of Pending is a long outage for a pod that scaled from zero. 5m moves on to
    # another zone's group sooner.
    "max-node-provision-time" = "5m"
  }

  cluster_autoscaler_args = merge(local.cluster_autoscaler_default_args, var.cluster_autoscaler_extra_args)
}

resource "aws_iam_role" "cluster_autoscaler" {
  count = var.enable_cluster_autoscaler ? 1 : 0

  name = "${local.name}-cluster-autoscaler"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_issuer}:sub" = "system:serviceaccount:${var.cluster_autoscaler_namespace}:${var.cluster_autoscaler_service_account}"
          "${local.oidc_issuer}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "cluster_autoscaler" {
  count = var.enable_cluster_autoscaler ? 1 : 0

  name = "cluster-autoscaler"
  role = aws_iam_role.cluster_autoscaler[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Describe calls do not support resource-level permissions.
        Sid    = "Describe"
        Effect = "Allow"
        Action = [
          "autoscaling:DescribeAutoScalingGroups",
          "autoscaling:DescribeAutoScalingInstances",
          "autoscaling:DescribeLaunchConfigurations",
          "autoscaling:DescribeScalingActivities",
          "autoscaling:DescribeTags",
          "ec2:DescribeImages",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplateVersions",
          "ec2:GetInstanceTypesFromInstanceRequirements",
          "eks:DescribeNodegroup",
        ]
        Resource = "*"
      },
      {
        # Writes only on groups tagged as owned by this cluster, so the role cannot resize
        # another cluster's groups in the same account.
        Sid    = "ScaleOwnedGroups"
        Effect = "Allow"
        Action = [
          "autoscaling:SetDesiredCapacity",
          "autoscaling:TerminateInstanceInAutoScalingGroup",
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:ResourceTag/k8s.io/cluster-autoscaler/${var.cluster_name}" = "owned"
          }
        }
      },
    ]
  })
}

resource "helm_release" "cluster_autoscaler" {
  count = var.enable_cluster_autoscaler ? 1 : 0

  name       = "cluster-autoscaler"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = var.cluster_autoscaler_chart_version
  namespace  = var.cluster_autoscaler_namespace

  values = concat([yamlencode({
    cloudProvider    = "aws"
    awsRegion        = data.aws_region.current.region
    fullnameOverride = "cluster-autoscaler"

    autoDiscovery = {
      clusterName = var.cluster_name
    }

    image = {
      tag = var.cluster_autoscaler_image_tag
    }

    rbac = {
      serviceAccount = {
        create = true
        name   = var.cluster_autoscaler_service_account
        annotations = {
          "eks.amazonaws.com/role-arn" = aws_iam_role.cluster_autoscaler[0].arn
        }
      }
    }

    # On the floor, so the autoscaler is never on a node it might remove.
    nodeSelector = {
      (local.pool_label_key) = "floor"
    }

    extraArgs = local.cluster_autoscaler_args
  })], var.cluster_autoscaler_values)

  # The tags the autoscaler discovers and is allowed to write must exist before it starts.
  depends_on = [
    aws_autoscaling_group_tag.burst,
    aws_iam_role_policy.cluster_autoscaler,
  ]
}
