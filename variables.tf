variable "cluster_name" {
  description = "Name of the existing EKS cluster the node groups join."
  type        = string
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster's IAM OIDC provider. The cluster-autoscaler role trusts it for IRSA. Required when enable_cluster_autoscaler is true; null otherwise."
  type        = string
  default     = null

  validation {
    condition     = var.oidc_provider_arn == null || can(regex("^arn:[^:]+:iam::[0-9]{12}:oidc-provider/.+$", var.oidc_provider_arn))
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

  # The floor requirement lives on the autoscaler and the placeholder, which are what need a
  # floor node. A module with both off may be burst only, beside an autoscaler that already runs.
  validation {
    condition     = sum([for zone in values(var.zones) : zone.floor_size + zone.burst_max]) >= 1
    error_message = "zones creates no node group: give at least one zone a floor_size or burst_max above 0."
  }
}

variable "burst_taint" {
  description = "Taint on burst nodes. Null means <label_prefix>/capacity=burst:NoSchedule. Set it when the workloads that should burst already tolerate a taint of their own, so they need no new toleration. effect is the Kubernetes spelling: NoSchedule, PreferNoSchedule or NoExecute."
  type = object({
    key    = string
    value  = string
    effect = optional(string, "NoSchedule")
  })
  default = null

  validation {
    condition     = var.burst_taint == null || contains(["NoSchedule", "PreferNoSchedule", "NoExecute"], var.burst_taint.effect)
    error_message = "burst_taint.effect must be NoSchedule, PreferNoSchedule or NoExecute."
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
  description = "Root volume size in GiB for every node. Null means 20 without a launch_template. Must stay null with a launch_template, which sets the size itself."
  type        = number
  default     = null
}

variable "launch_template" {
  description = "Launch template for every floor and burst group. version must be a number, such as aws_launch_template.this.latest_version: the API stores $Latest and $Default as numbers, and Terraform then plans a change on every run. With a launch template the module sends no disk_size. A template with a custom AMI also needs ami_type = \"CUSTOM\" and node_group_version and release_version left null."
  type = object({
    id      = string
    version = string
  })
  default = null

  validation {
    condition     = var.launch_template == null || can(regex("^lt-[0-9a-f]+$", var.launch_template.id))
    error_message = "launch_template.id looks like lt-0123456789abcdef0."
  }

  validation {
    condition     = var.launch_template == null || can(regex("^[0-9]+$", var.launch_template.version))
    error_message = "launch_template.version must be a version number, not $Latest or $Default."
  }
}

variable "node_group_version" {
  description = "Kubernetes version for every node group, such as 1.33. Null follows the cluster's version at creation."
  type        = string
  default     = null

  validation {
    condition     = var.node_group_version == null || can(regex("^[0-9]+\\.[0-9]+$", var.node_group_version))
    error_message = "node_group_version looks like 1.33."
  }
}

variable "release_version" {
  description = "EKS AMI release version for every node group, such as 1.33.0-20250101. Null takes the latest for the Kubernetes version at creation."
  type        = string
  default     = null
}

variable "update_config" {
  description = "How many nodes a node group update may take down at once. Set exactly one of max_unavailable (a count) or max_unavailable_percentage."
  type = object({
    max_unavailable            = optional(number)
    max_unavailable_percentage = optional(number)
  })
  default  = { max_unavailable = 1 }
  nullable = false

  validation {
    condition     = (var.update_config.max_unavailable == null) != (var.update_config.max_unavailable_percentage == null)
    error_message = "Set exactly one of update_config.max_unavailable and update_config.max_unavailable_percentage."
  }

  validation {
    condition     = var.update_config.max_unavailable == null ? true : var.update_config.max_unavailable >= 1 && var.update_config.max_unavailable <= 100
    error_message = "update_config.max_unavailable must be between 1 and 100."
  }

  validation {
    condition     = var.update_config.max_unavailable_percentage == null ? true : var.update_config.max_unavailable_percentage >= 1 && var.update_config.max_unavailable_percentage <= 100
    error_message = "update_config.max_unavailable_percentage must be between 1 and 100."
  }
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

variable "node_role_additional_policy_arns" {
  description = "Policy ARNs attached to the node role the module creates, on top of the worker, CNI and ECR read-only policies. Ignored when node_role_arn is set: attach them to that role yourself."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "node_labels" {
  description = "Extra Kubernetes labels on every node, floor and burst."
  type        = map(string)
  default     = {}
}

variable "floor_labels" {
  description = "Extra Kubernetes labels on floor nodes only, merged over node_labels. The <prefix>/capacity label always wins."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "burst_labels" {
  description = "Extra Kubernetes labels on burst nodes only, merged over node_labels. The <prefix>/capacity label always wins."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "asg_tag_propagate_at_launch" {
  description = "PropagateAtLaunch on the autoscaler tags of the burst Auto Scaling groups. The autoscaler reads the group's tags, so either value works for it. Set true if a tool re-adds a tag with PropagateAtLaunch=true, such as a park tool restoring k8s.io/cluster-autoscaler/enabled, or the next plan sets it back."
  type        = bool
  default     = false
  nullable    = false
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
  description = "cluster-autoscaler image tag. Pin it to the cluster's Kubernetes minor version: v1.33.x for a 1.33 cluster. Required with enable_cluster_autoscaler = true, because the chart's default tag follows the newest Kubernetes release, not yours, and the autoscaler supports only its own minor. Unused, and may stay null, when the module does not install the autoscaler."
  type        = string
  default     = null

  validation {
    condition     = var.cluster_autoscaler_image_tag == null || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+$", var.cluster_autoscaler_image_tag))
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

variable "headroom_memory_limit" {
  description = "Memory limit on each placeholder. Null sets none. Kubernetes rejects a limit below headroom_memory."
  type        = string
  default     = null
}

variable "headroom_security_context" {
  description = "Container securityContext for the placeholder, in Terraform field names. Null sets none. run_as_user and run_as_group are numbers."
  type = object({
    allow_privilege_escalation = optional(bool)
    privileged                 = optional(bool)
    read_only_root_filesystem  = optional(bool)
    run_as_non_root            = optional(bool)
    run_as_user                = optional(number)
    run_as_group               = optional(number)
    capabilities = optional(object({
      add  = optional(list(string))
      drop = optional(list(string))
    }))
    seccomp_profile = optional(object({
      type              = string
      localhost_profile = optional(string)
    }))
    se_linux_options = optional(object({
      level = optional(string)
      role  = optional(string)
      type  = optional(string)
      user  = optional(string)
    }))
  })
  default = null

  validation {
    condition = (
      var.headroom_security_context == null ? true :
      var.headroom_security_context.seccomp_profile == null ? true :
      contains(["RuntimeDefault", "Localhost", "Unconfined"], var.headroom_security_context.seccomp_profile.type)
    )
    error_message = "headroom_security_context.seccomp_profile.type must be RuntimeDefault, Localhost or Unconfined."
  }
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
