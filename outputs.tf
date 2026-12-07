output "floor_node_group_names" {
  description = "Floor node group names, by zone."
  value       = { for zone, group in aws_eks_node_group.floor : zone => group.node_group_name }
}

output "floor_node_group_arns" {
  description = "Floor node group ARNs, by zone."
  value       = { for zone, group in aws_eks_node_group.floor : zone => group.arn }
}

output "burst_node_group_names" {
  description = "Burst node group names, by zone."
  value       = { for zone, group in aws_eks_node_group.burst : zone => group.node_group_name }
}

output "burst_node_group_arns" {
  description = "Burst node group ARNs, by zone."
  value       = { for zone, group in aws_eks_node_group.burst : zone => group.arn }
}

output "floor_asg_names" {
  description = "Auto Scaling group behind each floor node group, by zone."
  value       = { for zone, group in aws_eks_node_group.floor : zone => group.resources[0].autoscaling_groups[0].name }
}

output "burst_asg_names" {
  description = "Auto Scaling group behind each burst node group, by zone. These carry the autoscaler's discovery tags."
  value       = { for zone, group in aws_eks_node_group.burst : zone => group.resources[0].autoscaling_groups[0].name }
}

output "node_role_arn" {
  description = "IAM role the nodes run as, created or passed in."
  value       = local.node_role_arn
}

output "cluster_autoscaler_role_arn" {
  description = "IRSA role of the cluster-autoscaler. Null when enable_cluster_autoscaler is false."
  value       = var.enable_cluster_autoscaler ? aws_iam_role.cluster_autoscaler[0].arn : null
}

output "headroom_priority_class_name" {
  description = "PriorityClass the headroom placeholder runs at. Null when enable_headroom is false."
  value       = var.enable_headroom ? kubernetes_priority_class_v1.headroom[0].metadata[0].name : null
}

output "capacity_label_key" {
  description = "Node label key, <prefix>/capacity, whose value is floor or burst. The burst taint uses the same key."
  value       = local.capacity_label_key
}

output "burst_toleration" {
  description = "Toleration a workload adds to be allowed onto burst nodes. Kubernetes field names, ready for yamlencode or a pod spec."
  value = {
    key      = local.burst_taint.key
    operator = "Equal"
    value    = local.burst_taint.value
    effect   = local.burst_taint.effect
  }
}

output "prefer_floor_affinity" {
  description = "Node affinity a burst-tolerating workload adds to fill the floor first, so burst nodes empty and scale down as soon as load drops. Kubernetes field names."
  value = {
    nodeAffinity = {
      preferredDuringSchedulingIgnoredDuringExecution = [{
        weight = 100
        preference = {
          matchExpressions = [{
            key      = local.capacity_label_key
            operator = "NotIn"
            values   = ["burst"]
          }]
        }
      }]
    }
  }
}
