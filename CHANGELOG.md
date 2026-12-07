# Changelog

## 1.0.0 (unreleased)

First release.

- A floor node group and a burst node group in each zone listed in `zones`. Floor groups are untainted with min = max = desired. Burst groups start at 0, carry the `<prefix>/burst=true:NoSchedule` taint, and grow only for pods that tolerate it.
- Both kinds of group ignore `desired_size` after creation.
- Auto-discovery and node-template tags on each burst group's Auto Scaling group, so the autoscaler finds the group and can scale it up from 0.
- cluster-autoscaler from the upstream chart, with an IRSA role whose scaling writes are limited to this cluster's groups, and flags chosen for scale-to-zero workloads.
- An optional headroom placeholder: a priority -1 pause Deployment that tolerates only the burst taint and prefers nodes that are not burst nodes.
- Builds every ARN from `data.aws_partition`, so the module works in commercial Regions and in GovCloud.
