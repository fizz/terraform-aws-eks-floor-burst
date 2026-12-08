# Headroom is the overprovisioning pattern from the cluster-autoscaler FAQ ("How can I
# configure overprovisioning with Cluster Autoscaler?"). Low-priority pause pods hold spare
# capacity. A pod that needs the room preempts one, the pause pod becomes unschedulable, and
# the autoscaler adds a node for it.

resource "kubernetes_priority_class_v1" "headroom" {
  count = var.enable_headroom ? 1 : 0

  metadata {
    name = var.headroom_priority_class_name
  }

  # Pods below --expendable-pods-priority-cutoff (default -10) do not cause a scale-up. -1 is
  # above that cutoff and below the default priority 0, so ordinary pods preempt it. The
  # FAQ's example uses -10, the lowest value that still counts.
  value = -1

  # A placeholder waits for room and does not evict other pods to get it.
  preemption_policy = "Never"
  global_default    = false
  description       = "Overprovisioning pause pods (cluster-autoscaler FAQ). Priority -1, never preempts."
}

resource "kubernetes_deployment_v1" "headroom" {
  count = var.enable_headroom ? 1 : 0

  metadata {
    name      = "floor-burst-headroom"
    namespace = var.headroom_namespace
    labels = {
      "app.kubernetes.io/name" = "floor-burst-headroom"
    }
  }

  # A placeholder may be Pending by design, waiting for a burst node. Waiting for the rollout
  # would hold the apply for the provider's full timeout and then fail it.
  wait_for_rollout = false

  # The placeholder holds spare room on the floor. With no floor it would only start a burst
  # node and keep it up.
  lifecycle {
    precondition {
      condition     = local.floor_node_count >= 1
      error_message = "enable_headroom needs at least one zone with floor_size >= 1. For burst-only groups, set enable_headroom = false."
    }
  }

  spec {
    replicas = var.headroom_replicas

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "floor-burst-headroom"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "floor-burst-headroom"
        }
      }

      spec {
        priority_class_name = kubernetes_priority_class_v1.headroom[0].metadata[0].name

        # Tolerates one taint: the burst taint, matched on key, value and effect.
        toleration {
          key      = local.burst_taint.key
          operator = "Equal"
          value    = local.burst_taint.value
          effect   = local.burst_taint.effect
        }

        # Prefers nodes whose capacity label is not burst.
        affinity {
          node_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 100
              preference {
                match_expressions {
                  key      = local.capacity_label_key
                  operator = "NotIn"
                  values   = ["burst"]
                }
              }
            }
          }
        }

        container {
          name  = "reserve"
          image = var.headroom_image

          resources {
            requests = {
              cpu    = var.headroom_cpu
              memory = var.headroom_memory
            }
            limits = var.headroom_memory_limit == null ? null : {
              memory = var.headroom_memory_limit
            }
          }

          dynamic "security_context" {
            for_each = var.headroom_security_context == null ? [] : [var.headroom_security_context]
            content {
              allow_privilege_escalation = security_context.value.allow_privilege_escalation
              privileged                 = security_context.value.privileged
              read_only_root_filesystem  = security_context.value.read_only_root_filesystem
              run_as_non_root            = security_context.value.run_as_non_root
              # The provider types these as strings.
              run_as_user  = security_context.value.run_as_user == null ? null : tostring(security_context.value.run_as_user)
              run_as_group = security_context.value.run_as_group == null ? null : tostring(security_context.value.run_as_group)

              dynamic "capabilities" {
                for_each = security_context.value.capabilities == null ? [] : [security_context.value.capabilities]
                content {
                  add  = capabilities.value.add
                  drop = capabilities.value.drop
                }
              }

              dynamic "seccomp_profile" {
                for_each = security_context.value.seccomp_profile == null ? [] : [security_context.value.seccomp_profile]
                content {
                  type              = seccomp_profile.value.type
                  localhost_profile = seccomp_profile.value.localhost_profile
                }
              }

              dynamic "se_linux_options" {
                for_each = security_context.value.se_linux_options == null ? [] : [security_context.value.se_linux_options]
                content {
                  level = se_linux_options.value.level
                  role  = se_linux_options.value.role
                  type  = se_linux_options.value.type
                  user  = se_linux_options.value.user
                }
              }
            }
          }
        }

        # Exits at once when preempted, so the preempting pod gets the room without delay.
        termination_grace_period_seconds = 0

        # pause makes no API calls and needs no token.
        automount_service_account_token = false
      }
    }
  }

  # No PodDisruptionBudget: preemption is how the placeholder gives its room back.
}
