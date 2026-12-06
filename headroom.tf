# Headroom: pause pods that hold a resource request and nothing else.
#
# A real pod that cannot fit preempts a placeholder at once and starts in seconds. The evicted
# placeholder goes Pending, and that Pending pod is what makes the autoscaler start a burst
# node, before the next real pod needs the room.

resource "kubernetes_priority_class_v1" "headroom" {
  count = var.enable_headroom ? 1 : 0

  metadata {
    name = var.headroom_priority_class_name
  }

  # -1, not lower. The autoscaler ignores Pending pods below its expendable cutoff (-10 by
  # default) when it decides to scale up. At -1 a Pending placeholder still starts a node,
  # and every pod at the default priority 0 still preempts it.
  value = -1

  # The placeholder never evicts anything to make room for itself.
  preemption_policy = "Never"
  global_default    = false
  description       = "Headroom placeholders. Preempted by any pod at priority 0 or above."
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
        priority_class_name              = kubernetes_priority_class_v1.headroom[0].metadata[0].name
        termination_grace_period_seconds = 0
        automount_service_account_token  = false

        container {
          name  = "pause"
          image = var.headroom_image

          resources {
            requests = {
              cpu    = var.headroom_cpu
              memory = var.headroom_memory
            }
            limits = {
              memory = var.headroom_memory
            }
          }
        }

        # The burst taint only. Never a toleration with no key, which tolerates every taint,
        # and never node.kubernetes.io/unschedulable, which would let a placeholder land on a
        # node being drained.
        toleration {
          key      = local.burst_taint.key
          operator = "Equal"
          value    = local.burst_taint.value
          effect   = local.burst_taint.effect
        }

        # Preferred, not required: prefer anything but burst. Without this, an empty burst
        # node scores highest under the scheduler's spreading, the placeholder lands there,
        # and its request keeps that node above the scale-down threshold for good. With it,
        # the placeholder sits on the floor while there is room and moves to burst only when
        # the floor is full, which is the room it exists to reserve.
        affinity {
          node_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 100
              preference {
                match_expressions {
                  key      = local.pool_label_key
                  operator = "NotIn"
                  values   = ["burst"]
                }
              }
            }
          }
        }
      }
    }
  }

  # No PodDisruptionBudget on purpose. The placeholder exists to be evicted.
}
