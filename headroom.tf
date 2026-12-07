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
  description       = "Spare-capacity placeholders for floor-burst. Any pod at priority 0 or above preempts them."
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
