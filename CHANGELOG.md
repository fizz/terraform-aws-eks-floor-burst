# Changelog

## 1.0.0 (unreleased)

First release.

- A floor node group and a burst node group in each zone listed in `zones`. Nodes carry the label `<prefix>/capacity`, `floor` or `burst`. Floor groups are untainted with min = max = desired. Burst groups start at 0, carry the `<prefix>/capacity=burst:NoSchedule` taint, and grow only for pods that tolerate it. The `capacity_label_key` output gives the key.
- Both kinds of group ignore `desired_size` after creation.
- Auto-discovery and node-template tags on each burst group's Auto Scaling group, so the autoscaler finds the group and can scale it up from 0.
- cluster-autoscaler from the upstream chart, with an IRSA role whose scaling writes are limited to this cluster's groups. The module sets `skip-nodes-with-local-storage=false`, `skip-nodes-with-system-pods=false`, `balance-similar-node-groups=true` and `expander=least-waste`; every other flag runs at the upstream default. `cluster_autoscaler_extra_args` overrides or adds flags.
- An optional headroom placeholder: a priority -1 pause Deployment that tolerates only the burst taint and prefers nodes that are not burst nodes.
- Builds every ARN from `data.aws_partition`, so the module works in commercial Regions and in GovCloud.
