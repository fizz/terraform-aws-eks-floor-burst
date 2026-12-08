locals {
  # arn:<partition>:iam::<account>:oidc-provider/<issuer host and path>
  oidc_issuer = var.oidc_provider_arn == null ? "" : element(split(":oidc-provider/", var.oidc_provider_arn), 1)

  # Flags the module sets. Anything not listed runs at the upstream default; timing flags such
  # as scale-down-unneeded-time, scale-down-delay-after-add and max-node-provision-time are
  # left alone. Only burst groups carry the discovery tags, so the scale-down flags below
  # never touch a floor node. cluster_autoscaler_extra_args overrides or adds any key.
  cluster_autoscaler_default_args = {
    # Upstream FAQ, "What types of pods can prevent CA from removing a node?": a pod with a
    # hostPath or non-memory emptyDir volume blocks removal unless annotated. Burst nodes
    # run stateless pods, so their local volumes are scratch and may go with the node.
    "skip-nodes-with-local-storage" = "false"

    # Same FAQ section: a kube-system pod without a PodDisruptionBudget blocks removal. The
    # headroom placeholder is such a pod, and it may land on a burst node.
    "skip-nodes-with-system-pods" = "false"

    # The AWS cloud provider README pairs one Auto Scaling group per zone with this flag, so
    # scale-ups are spread over the per-zone burst groups.
    "balance-similar-node-groups" = "true"

    # least-waste is the default from 1.33 and random before it. Set so every minor
    # version picks the group that leaves the least idle capacity.
    "expander" = "least-waste"
  }

  cluster_autoscaler_args = merge(local.cluster_autoscaler_default_args, var.cluster_autoscaler_extra_args)
}

resource "aws_iam_role" "cluster_autoscaler" {
  count = var.enable_cluster_autoscaler ? 1 : 0

  name = "${local.name}-cluster-autoscaler"
  tags = var.tags

  lifecycle {
    precondition {
      condition     = var.oidc_provider_arn != null
      error_message = "enable_cluster_autoscaler needs oidc_provider_arn: the autoscaler's IRSA role trusts it."
    }

    # The release pins the autoscaler to floor nodes, so it never runs on a node it may remove.
    precondition {
      condition     = local.floor_node_count >= 1
      error_message = "enable_cluster_autoscaler needs at least one zone with floor_size >= 1: the autoscaler runs on the floor. For burst-only groups beside an autoscaler that already runs, set enable_cluster_autoscaler = false."
    }
  }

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
      (local.capacity_label_key) = "floor"
    }

    extraArgs = local.cluster_autoscaler_args
  })], var.cluster_autoscaler_values)

  # The tags the autoscaler discovers and is allowed to write must exist before it starts.
  depends_on = [
    aws_autoscaling_group_tag.burst,
    aws_iam_role_policy.cluster_autoscaler,
  ]

  lifecycle {
    precondition {
      condition     = var.cluster_autoscaler_image_tag != null
      error_message = "enable_cluster_autoscaler needs cluster_autoscaler_image_tag, matched to the cluster's Kubernetes minor version."
    }
  }
}
