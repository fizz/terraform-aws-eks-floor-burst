# terraform-aws-eks-floor-burst

EKS nodes that go to zero when the pods on them do.

KEDA can scale a Deployment to zero replicas, but the nodes under it keep running and keep billing, because a managed node group does not shrink on its own and a cluster-autoscaler with default settings will not remove a node that has an `emptyDir` on it. This module splits the cluster's compute in two. A small **floor** is always on and runs everything that must not move. A tainted **burst** pool starts at zero, grows when a pod that tolerates it is Pending, and goes back to zero once those pods are gone.

```
                       one zone (repeated for each zone in `zones`)
  +--------------------------------------------------------------------------+
  |  FLOOR node group                     BURST node group                    |
  |  min = max = desired = floor_size     min 0, desired 0, max = burst_max   |
  |  label <prefix>/pool=floor            label <prefix>/pool=burst           |
  |  no taint                             taint <prefix>/burst=true:NoSchedule|
  |                                                                          |
  |  cluster-autoscaler  ---------------> grows and shrinks the burst group  |
  |  stateful pods, add-ons               scale-to-zero pods that tolerate    |
  |  headroom placeholder (priority -1)   the burst taint                     |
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
  instance_types    = ["t4g.large"]
  label_prefix      = "ramparts.dev"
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
  - key: ramparts.dev/burst      # module.nodes.burst_toleration
    operator: Equal
    value: "true"
    effect: NoSchedule
affinity:                           # module.nodes.prefer_floor_affinity
  nodeAffinity:
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        preference:
          matchExpressions:
            - key: ramparts.dev/pool
              operator: NotIn
              values: ["burst"]
```

The toleration allows the pod onto a burst node. The affinity makes it fill the floor first, so the burst nodes are the first to empty when load drops.

## One group per zone

An EBS volume lives in one Availability Zone, and a pod that mounts it can run only on a node in that zone. A node group that spans zones cannot be asked to grow in a particular zone. When a Pending pod's volume is in `us-east-1b`, the autoscaler needs a group whose nodes all land in `us-east-1b`. So each zone gets its own floor group and its own burst group, and `balance-similar-node-groups` keeps the burst groups even when no volume decides it.

A zone with `floor_size = 0` gets no floor group, and one with `burst_max = 0` gets no burst group. EKS rejects a group with a maximum of 0. At least one zone needs a floor node, because the autoscaler and the placeholder run there.

## Which workloads should tolerate burst

**Tolerate burst:** stateless workloads that scale to zero and back, such as KEDA ScaledObjects, queue workers, batch Jobs and preview environments. These can be stopped and started again anywhere without loss.

**Never tolerate burst:**

- **Anything with a zonal volume.** A StatefulSet with an EBS claim that lands on a burst node pins that node. When the node does go, the pod can return only to the same zone.
- **Single-replica services whose eviction is an outage.** A scale-down evicts the pod, and nothing serves until the replacement starts.
- **Stateful pods of any kind**, and anything with local data you would miss.
- **The cluster-autoscaler itself, CoreDNS, and controllers.** The module pins the autoscaler to the floor with a nodeSelector.

## The headroom placeholder

With `enable_headroom = true` (the default) the module runs `headroom_replicas` pause pods at priority -1. A real pod that does not fit preempts one, so it starts in seconds instead of waiting two or three minutes for a node. The evicted placeholder goes Pending, and that Pending pod is what makes the autoscaler start a burst node ahead of the next real pod.

- **Priority -1.** The autoscaler ignores Pending pods below its expendable cutoff, -10 by default, when it decides to scale up. A placeholder at -10 or lower would never start a node. At -1 it does, and every pod at the default priority 0 still preempts it.
- **`preemptionPolicy: Never`.** The placeholder never evicts anything to make room for itself.
- **The burst toleration and nothing else.** A toleration with no key tolerates every taint. A toleration for `node.kubernetes.io/unschedulable` would put the placeholder on cordoned nodes that are being drained.
- **A preferred affinity for `<prefix>/pool NotIn [burst]`, weight 100.** See the first lesson below.
- **No PodDisruptionBudget.** The placeholder exists to be evicted.
- **`wait_for_rollout = false`.** A Pending placeholder is normal, and Terraform must not wait for it.

Size `headroom_cpu` and `headroom_memory` to the largest pod you want to start without waiting, and keep the total small enough to fit on the floor.

## The autoscaler's flags

Each flag that differs from the default exists for scale-to-zero. Override any of them by key with `cluster_autoscaler_extra_args`.

| Flag | Value | Why |
|---|---|---|
| `scale-down-unneeded-time` | `20m` | Must outlast the workload's own wind-down: KEDA's `cooldownPeriod` (300s default) and the HPA's 300s scale-down stabilization. A shorter time removes the node while the pods are still deciding, and a workload that wakes soon after idling pays for a new node. |
| `scale-down-delay-after-add` | `15m` | A new burst node is empty until its pods pull images and start. This stops the autoscaler from reading that gap as unneeded. |
| `skip-nodes-with-local-storage` | `false` | The default never removes a node with an `emptyDir` or `hostPath` pod on it. Nearly every pod mounts an `emptyDir`, so with the default a burst node never returns to zero. |
| `skip-nodes-with-system-pods` | `false` | The default never removes a node with a non-DaemonSet `kube-system` pod. The placeholder lives in `kube-system`. |
| `balance-similar-node-groups` | `true` | Grows the per-zone burst groups evenly. |
| `expander` | `least-waste` | Picks the group that leaves the least idle capacity. Matters with mixed `burst_instance_types`. |
| `max-node-provision-time` | `5m` | When a zone is out of the instance type, gives up on that group after 5 minutes instead of 15 and tries another zone. |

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
  --cluster-name my-cluster --nodegroup-name my-cluster-floor-us-east-1a \
  --scaling-config minSize=1,maxSize=2,desiredSize=2
terraform apply
```

Lowering works the other way round. Desired above the new maximum is refused as well, so lower desired to the new size first (`minSize=1,maxSize=2,desiredSize=1`), then apply.

**4. Once local-storage skipping is off, mark the pods that must not move.** With `skip-nodes-with-local-storage=false`, the autoscaler will evict any pod on a node it wants to remove. Annotate stateful and single-replica pods that must not be evicted with `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`. Better still, keep them off burst nodes entirely. Do not put a PodDisruptionBudget on a one-replica pod: `minAvailable: 1` on one replica allows zero disruptions, and every drain of that node stops on it, which includes the autoscaler's scale-down and a node group upgrade.

## Inputs

See `variables.tf`. The required ones are `cluster_name`, `oidc_provider_arn`, `zones`, `instance_types`, `cluster_autoscaler_image_tag` and `label_prefix`. `label_prefix` is the domain part of the pool label and the burst taint (`<prefix>/pool`, `<prefix>/burst`). Use a domain you control, such as `ramparts.dev`, so the keys cannot collide with another author's. The ones worth reviewing on day one are `ami_type` (must match the instance architecture) and the `headroom_*` sizes.

## Outputs

| Output | What it is |
|---|---|
| `floor_node_group_names`, `floor_node_group_arns` | Floor groups, by zone. |
| `burst_node_group_names`, `burst_node_group_arns` | Burst groups, by zone. |
| `floor_asg_names`, `burst_asg_names` | The Auto Scaling group behind each node group, by zone. |
| `node_role_arn` | The node IAM role, created or passed in. |
| `cluster_autoscaler_role_arn` | The autoscaler's IRSA role. |
| `headroom_priority_class_name` | The placeholder's PriorityClass. |
| `pool_label_key` | `<prefix>/pool`. |
| `burst_toleration` | The toleration a workload adds to run on burst nodes. |
| `prefer_floor_affinity` | The node affinity that makes such a workload fill the floor first. |

## Licence

MIT.
