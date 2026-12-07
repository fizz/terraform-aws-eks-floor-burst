variable "cluster_name" {
  description = "Name of the existing EKS cluster the node groups join."
  type        = string
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster's IAM OIDC provider. The cluster-autoscaler role trusts it for IRSA."
  type        = string

  validation {
    condition     = can(regex("^arn:[^:]+:iam::[0-9]{12}:oidc-provider/.+$", var.oidc_provider_arn))
    error_message = "oidc_provider_arn must be an IAM OIDC provider ARN, arn:<partition>:iam::<account>:oidc-provider/<issuer>."
  }
}

variable "name" {
  description = "Prefix for node group and IAM role names. Defaults to cluster_name."
  type        = string
  default     = null
}

variable "zones" {
  description = <<-EOT
    One entry per Availability Zone, keyed by zone name. Each zone gets its own floor and burst
    group, per the cluster-autoscaler AWS README ("Common Notes and Gotchas"): pods with EBS
    volumes need "a single AZ ASG ... or an ASG-per-AZ" with --balance-similar-node-groups.
      subnet_ids - private subnets in that zone only.
      floor_size - nodes that are always on. 0 creates no floor group in the zone.
      burst_max  - most burst nodes the autoscaler may start in the zone. 0 creates no burst group.
  EOT
  type = map(object({
    subnet_ids = list(string)
    floor_size = optional(number, 1)
    burst_max  = optional(number, 2)
  }))

  validation {
    condition     = length(var.zones) > 0
    error_message = "zones needs at least one entry."
  }

  validation {
    condition     = alltrue([for zone in values(var.zones) : length(zone.subnet_ids) > 0])
    error_message = "Every zone needs at least one subnet."
  }

  validation {
    condition     = alltrue([for zone in values(var.zones) : zone.floor_size >= 0 && zone.burst_max >= 0])
    error_message = "floor_size and burst_max cannot be negative."
  }

  # The autoscaler and the headroom placeholder are pinned to floor nodes. With no floor
  # there is nothing to run the autoscaler on, and nothing to start the first burst node.
  validation {
    condition     = sum([for zone in values(var.zones) : zone.floor_size]) >= 1
    error_message = "At least one zone needs floor_size >= 1."
  }
}

variable "instance_types" {
  description = "Instance types for the floor groups. Must match ami_type's architecture."
  type        = list(string)
}

variable "burst_instance_types" {
  description = "Instance types for the burst groups. Defaults to instance_types. Keep them the same size as the floor, or least-waste and balance-similar-node-groups stop comparing like with like."
  type        = list(string)
  default     = null
}

variable "ami_type" {
  description = "EKS AMI type for every group. Use AL2023_ARM_64_STANDARD for Graviton instance types."
  type        = string
  default     = "AL2023_x86_64_STANDARD"
}

variable "burst_capacity_type" {
  description = "ON_DEMAND or SPOT for the burst groups. The floor is always ON_DEMAND."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.burst_capacity_type)
    error_message = "burst_capacity_type must be ON_DEMAND or SPOT."
  }
}

variable "disk_size" {
  description = "Root volume size in GiB for every node."
  type        = number
  default     = 20
}

variable "label_prefix" {
  description = "Domain-style prefix for the node label <prefix>/capacity (floor or burst) and the burst taint <prefix>/capacity=burst:NoSchedule. Use a domain you control, for example example.com, so the key cannot collide with anyone else's. Required: there is no neutral default."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", var.label_prefix))
    error_message = "label_prefix must be a DNS subdomain you control, for example example.com."
  }
}

variable "node_role_arn" {
  description = "Existing IAM role for the nodes. Null creates one with the worker, CNI and ECR read-only managed policies."
  type        = string
  default     = null
}

variable "node_labels" {
  description = "Extra Kubernetes labels on every node, floor and burst."
  type        = map(string)
  default     = {}
}

variable "tags" {
  description = "Tags on every AWS resource the module creates."
  type        = map(string)
  default     = {}
}

# --- cluster-autoscaler ---

variable "enable_cluster_autoscaler" {
  description = "Install the cluster-autoscaler and its IRSA role. Turn off only if one already runs in the cluster, with auto-discovery on."
  type        = bool
  default     = true
}

variable "cluster_autoscaler_image_tag" {
  description = "cluster-autoscaler image tag. Pin it to the cluster's Kubernetes minor version: v1.33.x for a 1.33 cluster. Required because the chart's default tag follows the newest Kubernetes release, not yours, and the autoscaler supports only its own minor."
  type        = string

  validation {
    condition     = can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+$", var.cluster_autoscaler_image_tag))
    error_message = "cluster_autoscaler_image_tag looks like v1.33.0."
  }
}

variable "cluster_autoscaler_chart_version" {
  description = "Version of the kubernetes/autoscaler cluster-autoscaler chart."
  type        = string
  default     = "9.61.0"
}

variable "cluster_autoscaler_namespace" {
  description = "Namespace for the cluster-autoscaler release."
  type        = string
  default     = "kube-system"
}

variable "cluster_autoscaler_service_account" {
  description = "Service account name. The IRSA trust policy is scoped to exactly this name in cluster_autoscaler_namespace."
  type        = string
  default     = "cluster-autoscaler"
}

variable "cluster_autoscaler_extra_args" {
  description = "Merged over the module's flags and passed as --key=value. Set a key to override one of the module's defaults. See the README for why each default is there."
  type        = map(string)
  default     = {}
}

variable "cluster_autoscaler_values" {
  description = "Extra Helm values, as YAML documents, applied after the module's own."
  type        = list(string)
  default     = []
}

# --- headroom placeholder ---

variable "enable_headroom" {
  description = "Run overprovisioning pause pods, as in the cluster-autoscaler FAQ, at priority -1: above --expendable-pods-priority-cutoff (default -10), so a preempted one still causes a scale-up."
  type        = bool
  default     = true
}

variable "headroom_replicas" {
  description = "Number of placeholder pods."
  type        = number
  default     = 1
}

variable "headroom_cpu" {
  description = "CPU each placeholder reserves. Size it to the largest pod you want to start without waiting for a node."
  type        = string
  default     = "500m"
}

variable "headroom_memory" {
  description = "Memory each placeholder reserves."
  type        = string
  default     = "512Mi"
}

variable "headroom_image" {
  description = "Image the placeholder runs. It does nothing; it only holds a resource request."
  type        = string
  default     = "registry.k8s.io/pause:3.9"
}

variable "headroom_namespace" {
  description = "Namespace for the placeholder Deployment."
  type        = string
  default     = "kube-system"
}

variable "headroom_priority_class_name" {
  description = "Name of the PriorityClass the placeholder runs at."
  type        = string
  default     = "floor-burst-headroom"
}
