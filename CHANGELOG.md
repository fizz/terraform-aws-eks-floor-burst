# Changelog

## 1.0.0 (unreleased)

First release.

- Nodes bill even when their workloads are at zero replicas, so each zone in `zones` gets two node groups. The floor group is untainted and fixed (min = max = desired). The burst group carries the `<prefix>/capacity=burst:NoSchedule` taint, and the autoscaler adds nodes to it when pods with the matching toleration are Pending as unschedulable; with no such pods it holds no nodes. Every node is labelled `<prefix>/capacity` with value `floor` or `burst`, and the `capacity_label_key` output returns the key.
- Both kinds of group ignore `desired_size` after creation.
- Auto-discovery and node-template tags on each burst group's Auto Scaling group, so the autoscaler finds the group and can scale it up from 0.
- cluster-autoscaler from the upstream chart, with an IRSA role whose scaling writes are limited to this cluster's groups. The module sets `skip-nodes-with-local-storage=false`, `skip-nodes-with-system-pods=false`, `balance-similar-node-groups=true` and `expander=least-waste`; every other flag runs at the upstream default. `cluster_autoscaler_extra_args` overrides or adds flags.
- An optional headroom placeholder: a priority -1 pause Deployment that tolerates only the burst taint and prefers nodes that are not burst nodes.
- Builds every ARN from `data.aws_partition`, so the module works in commercial Regions and in GovCloud.
