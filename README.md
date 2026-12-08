# terraform-aws-eks-floor-burst

EKS nodes that go to zero when the pods on them do.

A workload scaled to zero replicas still pays for the nodes it ran on: a managed node group keeps its instances, and a cluster-autoscaler at default settings keeps any node whose pods use a disk-backed `emptyDir`. This module gives each zone two node groups. The **floor** group is untainted and fixed in size, for pods that must not move. The **burst** group is tainted, and the Cluster Autoscaler sizes it: when pods that carry the burst toleration fail to schedule for lack of resources and wait Pending, the autoscaler adds burst nodes for them, and it removes those nodes after they become unneeded. With no such pods, the burst group holds no nodes.

```
                       one zone (repeated for each zone in `zones`)
  +--------------------------------------------------------------------------+
  |  FLOOR node group                     BURST node group                   |
  |  min = max = desired = floor_size     min 0, desired 0, max = burst_max  |
  |  label <prefix>/capacity=floor        label <prefix>/capacity=burst      |
  |  no taint                             taint <prefix>/capacity=burst,     |
  |                                       effect NoSchedule                  |
  |                                                                          |
  |  cluster-autoscaler  ---------------> grows and shrinks the burst group  |
  |  stateful pods, add-ons               scale-to-zero pods that tolerate   |
  |  headroom placeholder (priority -1)   the burst taint                    |
  +--------------------------------------------------------------------------+

  1. A KEDA-scaled workload wakes. Its pod preempts the placeholder on the floor and
     starts at once.
  2. The evicted placeholder is Pending. It tolerates the burst taint, so the
     autoscaler starts a burst node for it.
  3. Load drops. KEDA scales the workload to zero, the burst node empties, and after
     scale-down-unneeded-time the autoscaler removes it.
```

## Usage

```hcl
module "nodes" {
  source = "github.com/fizz/terraform-aws-eks-floor-burst?ref=<commit SHA>"

  cluster_name      = aws_eks_cluster.this.name
  oidc_provider_arn = aws_iam_openid_connect_provider.eks.arn
  instance_types    = ["m7g.large"]
  label_prefix      = "example.com"
  ami_type          = "AL2023_ARM_64_STANDARD"

  # The cluster's Kubernetes minor version. The autoscaler supports only its own minor.
  cluster_autoscaler_image_tag = "v1.33.0"

  zones = {
    "us-east-1a" = { subnet_ids = [aws_subnet.private_a.id], floor_size = 1, burst_max = 3 }
    "us-east-1b" = { subnet_ids = [aws_subnet.private_b.id], floor_size = 1, burst_max = 3 }
  }
}
```

The module needs the `aws`, `helm` and `kubernetes` providers configured against the cluster. [`examples/single-zone`](examples/single-zone/main.tf) and [`examples/two-zone-ebs`](examples/two-zone-ebs/main.tf) show the provider setup. Pin to a commit SHA, not a branch or a tag that can move.

Then let a scale-to-zero workload onto burst nodes. The module's outputs carry the snippets, with Kubernetes field names:

```yaml
tolerations:
  - key: example.com/capacity       # module.nodes.burst_toleration
    operator: Equal
    value: burst
    effect: NoSchedule
affinity:                           # module.nodes.prefer_floor_affinity
  nodeAffinity:
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        preference:
          matchExpressions:
            - key: example.com/capacity
              operator: NotIn
              values: ["burst"]
```

The toleration allows the pod onto a burst node. The affinity makes it fill the floor first, so the burst nodes are the first to empty when load drops.

## One group per zone

The autoscaler scales a node group, not a zone. EBS volumes are zonal, so a pod bound to a volume needs a node in that volume's zone. The cluster-autoscaler [AWS cloud provider README](https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/cloudprovider/aws/README.md) (Common Notes and Gotchas) recommends a single-zone Auto Scaling group per zone, with `--balance-similar-node-groups`, for this case. The module follows it: each zone gets its own floor group and burst group.

A zone with `floor_size = 0` gets no floor group, and one with `burst_max = 0` gets no burst group. EKS rejects a group with a maximum of 0. With the autoscaler or the placeholder on, at least one zone needs a floor node, because they run there.

**Burst only.** A cluster that already runs an autoscaler, and whose workloads already tolerate a taint of their own, can use the module for burst groups alone: set `enable_cluster_autoscaler = false`, `enable_headroom = false`, `floor_size = 0` in every zone, and `burst_taint` to the taint the workloads tolerate. `oidc_provider_arn` is then not needed. One module call per pool, each with its own `name`, gives one burst group per zone per pool.

## Replacing a group

Some changes replace a node group: `instance_types` (or `burst_instance_types`), `ami_type`, `burst_capacity_type`, `disk_size`, a zone's `subnet_ids`, the node role, and the launch template ID. Each group name ends in an 8-character hash of these inputs, such as `my-cluster-floor-us-east-1a-4d3ff5db`. A replacement therefore gets a new name, and both groups are `create_before_destroy`. The plan shows `+/-`. The new group's nodes join first, then EKS drains and deletes the old group, so the floor never drops to zero nodes. Changes EKS makes in place keep the name: the launch template version, labels, `update_config`, `floor_size` and `burst_max`.

Read the names from the `floor_node_group_names` and `burst_node_group_names` outputs, not from a pattern.

Two things to check before an apply that replaces a floor group:

- **Room for both groups.** For a while the old and new groups run at the same time, so the account's EC2 quota needs room for both.
- **Pods the drain cannot evict.** A PodDisruptionBudget that allows zero disruptions stops the old group's drain (see Lessons, 4). EKS gives up after its drain timeout and fails the delete.

Upgrading from 1.1.0 or 1.0.0 replaces every existing group once, create-first, because the names gain the hash. Plan before you apply, and expect one `+/-` per group.

## Which workloads should tolerate burst

**Tolerate burst:** stateless workloads that scale to zero and back, such as KEDA ScaledObjects, queue workers, batch Jobs and preview environments. These can be stopped and started again anywhere without loss.

**Never tolerate burst:**

- **Anything with a zonal volume.** A StatefulSet with an EBS claim that lands on a burst node pins that node. When the node does go, the pod can return only to the same zone.
- **Single-replica services whose eviction is an outage.** A scale-down evicts the pod, and nothing serves until the replacement starts.
- **Stateful pods of any kind**, and anything with local data you would miss.
- **The cluster-autoscaler itself, CoreDNS, and controllers.** The module pins the autoscaler to the floor with a nodeSelector.

## The headroom placeholder

With `enable_headroom = true` (the default) the module runs `headroom_replicas` pause pods. This is the overprovisioning setup from the cluster-autoscaler [FAQ](https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md#how-can-i-configure-overprovisioning-with-cluster-autoscaler): a pod that needs the room preempts a pause pod, the pause pod becomes unschedulable, and the autoscaler adds a node for it.

- **Priority -1.** Pods below `--expendable-pods-priority-cutoff` (default -10) do not cause a scale-up. -1 is above the cutoff, and pods at the default priority 0 preempt it. The FAQ's example uses -10.
- **`preemptionPolicy: Never`.** A placeholder waits for room and does not evict other pods to get it.
- **One toleration, for the burst taint.**
- **A preferred node affinity for `<prefix>/capacity NotIn [burst]`, weight 100.**
- **No PodDisruptionBudget.** Preemption is how the placeholder gives its room back.
- **`wait_for_rollout = false`.** A Pending placeholder is normal, and Terraform must not wait for it.

Size `headroom_cpu` and `headroom_memory` to the largest pod you want to start without waiting, and keep the total small enough to fit on the floor.

## The autoscaler's flags

The module sets four flags. Every other flag, including the scale-down timers and `max-node-provision-time`, runs at the upstream default. Only the burst groups carry the discovery tags, so the scale-down flags apply only to burst nodes. Override or add any flag by key with `cluster_autoscaler_extra_args`.

| Flag | Value | Why |
|---|---|---|
| `skip-nodes-with-local-storage` | `false` | The FAQ lists pods with `hostPath` or non-memory `emptyDir` volumes as blocking scale-down. Burst nodes run stateless pods, so their local volumes are scratch. |
| `skip-nodes-with-system-pods` | `false` | The FAQ lists `kube-system` pods without a PodDisruptionBudget as blocking scale-down. The placeholder is one, and it can land on a burst node. |
| `balance-similar-node-groups` | `true` | The AWS cloud provider README pairs it with one Auto Scaling group per zone. |
| `expander` | `least-waste` | The default from 1.33, `random` before it. Set so every minor version behaves the same. |

## Working with eks-park, eks-pv-az and terraform-aws-parked-page

**[eks-park](https://github.com/fizz/eks-park)** switches the cluster's compute off for a while. A full park scales the autoscaler to 0. A partial park leaves the autoscaler running for the groups that stay up and removes the `k8s.io/cluster-autoscaler/enabled` tag from the parked groups' Auto Scaling groups, because otherwise the autoscaler starts the parked group again within minutes. Two things follow for this module:

- **Do not run `terraform apply` while the cluster is parked.** This module manages the discovery tags, so an apply puts the tag back on a parked burst group and the autoscaler starts its nodes. An apply also resets each floor group's minimum to `floor_size` while the park has desired at 0, and the node group API rejects a minimum above desired. Unpark first, then apply.
- **Desired is ignored on both pools**, so an apply after unpark does not fight the sizes eks-park restored.

**[eks-pv-az](https://github.com/fizz/eks-pv-az)** moves EBS volumes stranded in a zone with no usable node. When you change `zones`, or after an unpark brings nodes back in other zones, run it in `heal` mode before you apply add-ons. A Helm release that waits for readiness times out on a pod that is Pending with `volume node affinity conflict`.

**[terraform-aws-parked-page](https://github.com/fizz/terraform-aws-parked-page)** serves a maintenance page while the cluster is parked. With `--delete-lbs`, eks-park points the cluster's hostnames at it before it deletes the load balancers.

## Lessons

**1. A one-node floor deadlocks rollouts of add-ons with a required pod anti-affinity.** Several charts ship `requiredDuringSchedulingIgnoredDuringExecution` anti-affinity on their own pods, keyed on the hostname. On one floor node the running pod's rule rejects its own replacement, so the new pod stays Pending, and the rollout never finishes. Without the burst toleration it cannot use a burst node either. Set the add-on's anti-affinity to preferred, or run two or more floor nodes. `examples/single-zone` uses two for this reason.

**2. Requests sized to measured use can saturate the floor while the autoscaler sees nothing to do.** The autoscaler acts only on Pending pods. Size requests to typical use, run a busy hour, and the floor's real CPU can be at 100% while every pod is scheduled and nothing is Pending. Pods slow down, probes time out, and no node starts. Size the floor by measured use at peak, not by the sum of requests, and leave the placeholder room on top.

**3. The node group API rejects a minimum above desired.** Terraform ignores desired, so raising `floor_size` from 1 to 2 sends `min = 2, max = 2` with desired still 1, and EKS refuses it. Raise desired first, then apply:

```bash
aws eks update-nodegroup-config --region us-east-1 \
  --cluster-name my-cluster --nodegroup-name my-cluster-floor-us-east-1a-4d3ff5db \
  --scaling-config minSize=1,maxSize=2,desiredSize=2
terraform apply
```

Lowering works the other way round. Desired above the new maximum is refused as well, so lower desired to the new size first (`minSize=1,maxSize=2,desiredSize=1`), then apply.

**4. Once local-storage skipping is off, mark the pods that must not move.** With `skip-nodes-with-local-storage=false`, the autoscaler will evict any pod on a node it wants to remove. Annotate stateful and single-replica pods that must not be evicted with `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`. Better still, keep them off burst nodes entirely. Do not put a PodDisruptionBudget on a one-replica pod: `minAvailable: 1` on one replica allows zero disruptions, and every drain of that node stops on it, which includes the autoscaler's scale-down and a node group upgrade.

## Inputs

The required ones are `cluster_name`, `oidc_provider_arn` (only with the autoscaler on), `zones`, `instance_types`, `cluster_autoscaler_image_tag` (only with the autoscaler on) and `label_prefix`. `label_prefix` is the domain part of the `<prefix>/capacity` key, which is both the node label (`floor` or `burst`) and the burst taint key (`<prefix>/capacity=burst:NoSchedule`). Use a domain you control, such as `example.com`, so the key cannot collide with another author's. The ones worth reviewing on day one are `ami_type` (must match the instance architecture) and the `headroom_*` sizes. `variables.tf` has the full descriptions.

| Input | Type | Default | What it does |
|---|---|---|---|
| `cluster_name` | `string` | required | The existing EKS cluster the groups join. |
| `oidc_provider_arn` | `string` | `null` | The cluster's IAM OIDC provider, trusted by the autoscaler's IRSA role. Required with `enable_cluster_autoscaler = true`. |
| `burst_taint` | `object({ key, value, effect })` | `null` | Taint on burst nodes. Null means `<prefix>/capacity=burst:NoSchedule`. `effect` defaults to `NoSchedule`. |
| `zones` | `map(object)` | required | Per zone: `subnet_ids`, `floor_size` (default 1), `burst_max` (default 2). |
| `instance_types` | `list(string)` | required | Floor instance types. |
| `label_prefix` | `string` | required | Domain prefix of the `<prefix>/capacity` label and taint. |
| `cluster_autoscaler_image_tag` | `string` | `null` | Autoscaler image tag, matched to the cluster's minor version. Required with `enable_cluster_autoscaler = true`. |
| `name` | `string` | `null` | Prefix for group and role names. Defaults to `cluster_name`. |
| `burst_instance_types` | `list(string)` | `null` | Burst instance types. Defaults to `instance_types`. |
| `ami_type` | `string` | `"AL2023_x86_64_STANDARD"` | EKS AMI type for every group. |
| `burst_capacity_type` | `string` | `"ON_DEMAND"` | `ON_DEMAND` or `SPOT` for burst. The floor is always On-Demand. |
| `disk_size` | `number` | `null` | Root volume GiB. Null means 20. Must stay null with `launch_template`. |
| `launch_template` | `object({ id, version })` | `null` | Launch template for every floor and burst group. The module then sends no `disk_size`. `version` must be a number. |
| `node_group_version` | `string` | `null` | Kubernetes version for every group, such as `1.33`. |
| `release_version` | `string` | `null` | EKS AMI release version for every group. |
| `update_config` | `object({ max_unavailable, max_unavailable_percentage })` | `{ max_unavailable = 1 }` | Nodes an update may take down at once. Set exactly one field. |
| `node_role_arn` | `string` | `null` | Existing node role. Null creates one. |
| `node_role_additional_policy_arns` | `list(string)` | `[]` | Extra policies on the role the module creates. Ignored when `node_role_arn` is set. |
| `node_labels` | `map(string)` | `{}` | Labels on every node. |
| `floor_labels` | `map(string)` | `{}` | Labels on floor nodes, over `node_labels`. The capacity label wins. |
| `burst_labels` | `map(string)` | `{}` | Labels on burst nodes, over `node_labels`. The capacity label wins. |
| `tags` | `map(string)` | `{}` | Tags on every AWS resource the module creates. |
| `asg_tag_propagate_at_launch` | `bool` | `false` | `PropagateAtLaunch` on the burst groups' autoscaler tags. See below. |
| `enable_cluster_autoscaler` | `bool` | `true` | Install the autoscaler and its IRSA role. |
| `cluster_autoscaler_chart_version` | `string` | `"9.61.0"` | Upstream chart version. |
| `cluster_autoscaler_namespace` | `string` | `"kube-system"` | Namespace of the release. |
| `cluster_autoscaler_service_account` | `string` | `"cluster-autoscaler"` | Service account the IRSA trust is scoped to. |
| `cluster_autoscaler_extra_args` | `map(string)` | `{}` | Flags merged over the module's four. |
| `cluster_autoscaler_values` | `list(string)` | `[]` | Extra Helm values documents. |
| `enable_headroom` | `bool` | `true` | Run the headroom placeholder. |
| `headroom_replicas` | `number` | `1` | Placeholder pods. |
| `headroom_cpu` | `string` | `"500m"` | CPU request per placeholder. |
| `headroom_memory` | `string` | `"512Mi"` | Memory request per placeholder. |
| `headroom_memory_limit` | `string` | `null` | Memory limit per placeholder. Null sets none. |
| `headroom_security_context` | `object` | `null` | Container `securityContext` for the placeholder, in Terraform field names. |
| `headroom_image` | `string` | `"registry.k8s.io/pause:3.9"` | Placeholder image. |
| `headroom_namespace` | `string` | `"kube-system"` | Namespace of the placeholder. |
| `headroom_priority_class_name` | `string` | `"floor-burst-headroom"` | The placeholder's PriorityClass. |

### Launch template

```hcl
module "nodes" {
  # ... the required inputs ...

  launch_template = {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }
}
```

The template applies to every floor and burst group. Set the root volume in its block device mappings and leave `disk_size` null; the node group API rejects both together, and the module fails the plan if `disk_size` is set. Pass a version number, not `$Latest`: the API stores the number, and Terraform would plan a change on every run. A template with a custom AMI also needs `ami_type = "CUSTOM"`, with `node_group_version` and `release_version` left null.

### `asg_tag_propagate_at_launch`

The autoscaler reads tags on the Auto Scaling group, so `PropagateAtLaunch` does not matter to it. It matters to Terraform, which plans a change whenever the live value differs from the input. Leave it `false`, the 1.0.0 value, unless a tool re-adds the tags with `PropagateAtLaunch=true`, such as a park tool that removes `k8s.io/cluster-autoscaler/enabled` and puts it back at unpark. Then set it to `true`, or every plan after an unpark sets the tag back. Changing it on an existing deployment plans a change to every burst group's autoscaler tags.

## Outputs

| Output | What it is |
|---|---|
| `floor_node_group_names`, `floor_node_group_arns` | Floor groups, by zone. |
| `burst_node_group_names`, `burst_node_group_arns` | Burst groups, by zone. |
| `floor_asg_names`, `burst_asg_names` | The Auto Scaling group behind each node group, by zone. |
| `node_role_arn` | The node IAM role, created or passed in. |
| `cluster_autoscaler_role_arn` | The autoscaler's IRSA role. |
| `headroom_priority_class_name` | The placeholder's PriorityClass. |
| `capacity_label_key` | `<prefix>/capacity`, the node label key and the burst taint key. |
| `burst_toleration` | The toleration a workload adds to run on burst nodes. |
| `prefer_floor_affinity` | The node affinity that makes such a workload fill the floor first. |

## Licence

MIT.
