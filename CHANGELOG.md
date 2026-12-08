# Changelog

## 1.3.1 (unreleased)

`cluster_autoscaler_image_tag` defaults to `null`. It is required only with `enable_cluster_autoscaler = true`, and a precondition on the autoscaler's Helm release says so. A burst-only module beside an existing autoscaler no longer sets a tag it never uses.

## 1.3.0 (2026-12-08)

Burst-only groups, for clusters whose workloads already tolerate a taint of their own and already run an autoscaler. Every new input is optional, and its default plans the same as 1.2.0, except for one new ASG tag per entry in `node_labels` and `burst_labels`.

- `burst_taint` (`{ key, value, effect }`) replaces the burst taint. Null keeps `<prefix>/capacity=burst:NoSchedule`. The `<prefix>/capacity` label stays either way. `effect` takes the Kubernetes spelling, and the module converts it for the node group API.
- A module with `enable_cluster_autoscaler = false` and `enable_headroom = false` may set `floor_size = 0` in every zone. The floor requirement moved from the `zones` validation to preconditions on the autoscaler's IAM role and the placeholder, which are what need a floor. `zones` now rejects only a configuration that creates no group.
- `oidc_provider_arn` defaults to `null`. It is required only with `enable_cluster_autoscaler = true`, and a precondition says so.
- Every burst label gets a `k8s.io/cluster-autoscaler/node-template/label/<key>` tag, so a pod that selects a burst label matches the group while it is at 0, even when the autoscaler's role cannot call `eks:DescribeNodegroup`.
- The `disk_size` with `launch_template` precondition is on the burst groups too, because a burst-only module has no floor group.

## 1.2.0 (2026-12-07)

A node group replacement now creates the new group before it deletes the old one, so a floor group no longer drops to zero nodes when its instance type changes.

- Each group name ends in an 8-character hash of the inputs that replace a group: instance types, `ami_type`, capacity type, disk size, the zone's subnets, the node role and the launch template ID. Example: `my-cluster-floor-us-east-1a-4d3ff5db`. Changes EKS makes in place (launch template version, labels, `update_config`, sizes) keep the name.
- `aws_eks_node_group.floor` and `aws_eks_node_group.burst` are `create_before_destroy`.
- A precondition fails the plan when a group name is longer than the 63 characters EKS allows.
- `node_group_name_prefix` is not used: the provider caps the prefix at 37 characters, and `<cluster>-floor-<zone>-` is longer for many GovCloud clusters.
- The burst ASG tags are not `create_before_destroy`. With it, a plan that replaces one zone's burst group and removes another zone's has a dependency cycle. An old burst group loses its autoscaler tags shortly before it is deleted.

**Upgrade effect:** every existing group is replaced once, create-first, because the names gain the hash. The plan shows one `+/-` per group. For a while the old and new groups run side by side, so the EC2 quota needs room for both. A PodDisruptionBudget that allows zero disruptions stops the old group's drain.

## 1.1.0 (2026-12-06)

Every new input is optional, and its default plans the same as 1.0.0.

- `launch_template` (`{ id, version }`) puts a launch template on every floor and burst group. With it set, the module sends no `disk_size`, and the plan fails if `disk_size` is set. `version` must be a version number; `$Latest` and `$Default` are rejected.
- `disk_size` now defaults to `null`, which means 20 GiB when there is no launch template.
- `node_role_additional_policy_arns` attaches more policies to the node role the module creates. It is ignored when `node_role_arn` is set.
- `update_config` sets `max_unavailable` or `max_unavailable_percentage` on every group, exactly one of the two. Default `{ max_unavailable = 1 }`.
- `node_group_version` and `release_version` pass through to every group.
- `floor_labels` and `burst_labels` add labels to one kind of group, merged over `node_labels`. The `<prefix>/capacity` label always wins.
- `headroom_security_context` sets the placeholder container's `securityContext`, and `headroom_memory_limit` sets its memory limit.
- `asg_tag_propagate_at_launch` sets `PropagateAtLaunch` on the burst groups' autoscaler tags. Default `false`, as in 1.0.0. Set `true` when a tool re-adds a tag with `PropagateAtLaunch=true`, so plans do not set it back.
- `scripts/check-ascii.sh` takes the directory to check as an optional argument.

## 1.0.0 (2026-12-06)

First release.

- Nodes bill even when their workloads are at zero replicas, so each zone in `zones` gets two node groups. The floor group is untainted and fixed (min = max = desired). The burst group carries the `<prefix>/capacity=burst:NoSchedule` taint, and the autoscaler adds nodes to it when pods with the matching toleration are Pending as unschedulable; with no such pods it holds no nodes. Every node is labelled `<prefix>/capacity` with value `floor` or `burst`, and the `capacity_label_key` output returns the key.
- Both kinds of group ignore `desired_size` after creation.
- Auto-discovery and node-template tags on each burst group's Auto Scaling group, so the autoscaler finds the group and can scale it up from 0.
- cluster-autoscaler from the upstream chart, with an IRSA role whose scaling writes are limited to this cluster's groups. The module sets `skip-nodes-with-local-storage=false`, `skip-nodes-with-system-pods=false`, `balance-similar-node-groups=true` and `expander=least-waste`; every other flag runs at the upstream default. `cluster_autoscaler_extra_args` overrides or adds flags.
- An optional headroom placeholder: a priority -1 pause Deployment that tolerates only the burst taint and prefers nodes that are not burst nodes.
- Builds every ARN from `data.aws_partition`, so the module works in commercial Regions and in GovCloud.
