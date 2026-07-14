# PoC For Kueue with late-binding via Claimable Workloads

## Introduction and executive summary

This proof of concept tackles the reconciliation of late-binding on k8s via Kueue.

On bare Kubernetes (no Kueue), the issue is that because pods are immutable after creation, we can't make pods that are tailored for a specific payload.
We can't do that because when the pilot pod is created, we don't know yet which paylods it's going to run.
Once the payload arrives, we can't define a new pod (that would be push, without Kueue it would queue all over again competing with all pods), and we can't mutate the existing pod volumes and volumeMounts (they're immutable).

Kueue however works in a decoupled way to the kube-scheduler: it manages the queues/cohorts itself, but doesn't manage the actual pod placement (which is done by kube-scheduler).
When a Kueue Workload is created, it sits in the queue until Kueue considers it ready for admission.
Once admitted, Kueue releases the workload's pods to kube-scheduler, either by unsuspending the managing Job (whose controller then creates the pods), or by removing the scheduling gate from already-created pods.
Kueue itself never creates pods.

Our PoC uses neither path: the Workload is deliberately podless, and we attach our own gated pods and ungate them ourselves.
We exploit the fact that, in contrast with vanilla k8s (where pods would become pending after creation), Kueue is inherently close to late-binding (it admits our podless Workload and holds the quota without ever creating or needing pods).
Kueue admits a podless Workload and holds the quota, decoupled from any pod.

What this PoC provides is a series of reproducible manifests and scripts, that one can follow to reproduce late binding on a cluster with no other dependencies (e.g. works on an isolated Kind cluster).
It works as follows, summarised in the following example flow:

1. We (or a hypothetical controller) create a Kueue Workload, which queues until admitted. This workload is only relevant to communicate to Kueue the resource allocation we need. In this poc it's **podless**.
2. Once the workload is addmitted, we claim our spot/seat, and temporarily hold the "spot" via a holder (seat warm on node W). This can simulate our pilot waiting for a payload to be assigned/bound.
3. Match time: The late-binding step happens here, we get the payload and we assign it to replace our holder, pinning it to W. Then we **delete the holder, ungate the payload**. By ungating it we release it to kube-scheduler to place and run the pod). Because from Kueue's perspective nothing changes (same workload), kube-scheduler only sees one pod being replaced by another of the same size/resource on the same node, so should have no trouble placing it there really quickly, as we're reusing the existing resource allocation from the Workload.
4. The payload runs. The Workload object itself is never modified.
5. Pilot may repeat the process and take another job if the allocation allows it. Once finished, it cleans up.


## Files

| File | Role |
|---|---|
| `01-queues.yaml` | ResourceFlavor + ClusterQueue (deliberately tiny: 1 cpu / 1Gi) + LocalQueue |
| `02-claimable-workload.yaml` | The shape-first Workload (500m/256Mi × 1 seat), created directly |
| `03-blocker-job.yaml` | Normal Kueue job that fills the quota (queueing demo) |
| `04-holder-pod.yaml` | Pause holder, born gated, claims the Workload via label |
| `05-payload-pod.yaml` | Late-bound payload: busybox + RSE `subPath: alice` + uid 1000 |
| `06-payload-oversized.yaml` | Negative test: 2 cpu request against a 500m shape |
| `attachctl.sh` | The off-tree "webhook+controller" logic: fit check, seat accounting, flavor stamping, gate removal, timed hand-off |

Pods are born with the scheduling gate in their manifests because gates can only be set
at creation (when implemented as a proper controller, a mutating webhook injects it), and `attachctl.sh` performs the rest (validate, stamp, ungate).

## Reproduce

Feel free to run this on a brand new kind cluster, the poc is self contained and has no SRCNet dependencies.

```bash
# 0. Install Kueue (v0.10.2) and set up quota
kubectl apply --server-side \
  -f https://github.com/kubernetes-sigs/kueue/releases/download/v0.10.2/manifests.yaml
kubectl -n kueue-system rollout status deploy/kueue-controller-manager --timeout=240s
kubectl apply -f 01-queues.yaml

# Seed the fake RSE on the node (pre-existing shared POSIX data)
# Assuming this is run via kind, use the following docker exec, otherwise run these by hand:
docker exec kind-control-plane sh -c \
  'mkdir -p /mnt/rse08/alice /mnt/rse08/bob &&
   echo "ALICE-ONLY data (ds-42)" > /mnt/rse08/alice/secret.txt &&
   echo "BOB-ONLY data (ds-99)"  > /mnt/rse08/bob/secret.txt'

# 1. QUEUEING: fill quota, submit the claimable Workload, watch it wait
kubectl apply -f 03-blocker-job.yaml
kubectl apply -f 02-claimable-workload.yaml
kubectl get workload pilot-slot-a7 \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}: {.message}{"\n"}{end}'
#   -> QuotaReserved=False: ... insufficient unused quota for cpu ..., 500m more needed
# this essentially proves that our workload will queue because the cluster is busy, we're not "cheating" anything.

# 2. ADMISSION (podless): free the quota, watch admission + charge
kubectl delete job quota-blocker
kubectl get workload pilot-slot-a7 -o jsonpath='{.status.admission}'
kubectl get clusterqueue poc-cq -o jsonpath='{.status.flavorsUsage}'
kubectl get pods    # -> No resources found (!)

# 3. HOLD: attach the pause holder, this claims our resource allocation until the real payload arrives.
kubectl apply -f 04-holder-pod.yaml
./attachctl.sh attach pilot-slot-a7 holder-slot-0
kubectl wait --for=condition=Ready pod/holder-slot-0 --timeout=60s

# 4. NEGATIVE TESTS
# a. We can't run oversized payloads, only the ones that fit the allocated resources.
# b. We also don't run the payload until the capacity is freed (currently held by the holder, but could be also claimed by other payloads).
#    In other words, a plain 'attach' needs a free slot/seat, but the holder occupies the only one (in this case 1/1), so the payload is denied.
#    That pod seat's resources are freed only by swapping the holder out, which is what 'handoff' (in step 5) does.
kubectl apply -f 06-payload-oversized.yaml
./attachctl.sh handoff pilot-slot-a7 holder-slot-0 payload-oversized
#   -> attachctl: DENIED: cpu request 2 exceeds shape 500m   (pod left gated)
kubectl delete pod payload-oversized --grace-period=0
kubectl apply -f 05-payload-pod.yaml
./attachctl.sh attach pilot-slot-a7 payload-usera
#   -> attachctl: DENIED: no free seat (1/1 in use)

# 5. LATE-BIND HAND-OFF
# Unlike the plain 'attach' above (denied: no free seat), handoff counts the outgoing holder's seat as the one being vacated, so the payload fits. It pins the payload to the holder's node, deletes the holder, and un-gates the payload, releasing it to kube-scheduler to take the holder's place.
./attachctl.sh handoff pilot-slot-a7 holder-slot-0 payload-usera
#   -> attachctl: HAND-OFF COMPLETE: payload-usera Running 1279 ms after holder deletion
kubectl logs payload-usera

# 6. RECYCLE + RELEASE
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/payload-usera --timeout=60s
kubectl delete pod payload-usera --grace-period=0
kubectl apply -f 04-holder-pod.yaml && ./attachctl.sh attach pilot-slot-a7 holder-slot-0
kubectl delete pod holder-slot-0 --grace-period=0
kubectl delete workload pilot-slot-a7
kubectl get clusterqueue poc-cq -o jsonpath='{.status.flavorsUsage}'
#   -> cpu total "0", memory total "0"
```

## Results (actual output)

```
# queueing (not a reservation bypass):
QuotaReserved=False: couldn't assign flavors to pod set slot: insufficient unused
quota for cpu in flavor default-flavor, 500m more needed

# admitted, podless, quota charged:
{"clusterQueue":"poc-cq","podSetAssignments":[{"count":1,"flavors":{"cpu":"default-flavor",
"memory":"default-flavor"},"name":"slot","resourceUsage":{"cpu":"500m","memory":"256Mi"}}]}
flavorsUsage: cpu total 500m, memory total 256Mi ; pods: No resources found

# enforcement:
attachctl: DENIED: cpu request 2 exceeds shape 500m
attachctl: DENIED: no free seat (1/1 in use)

# the late-binding hand-off:
attachctl: FIT OK: payload-usera (400m/128Mi) <= shape (500m/256Mi), seat 1/1
attachctl: pinned payload-usera to node kind-control-plane (holder's node)
attachctl: HAND-OFF COMPLETE: payload-usera Running 1279 ms after holder deletion

# the payload (created at bind time, impossible to express at reservation time):
[payload] identity: uid=1000 gid=0(root) groups=0(root)
[payload] my /data view (subPath=alice): secret.txt
[payload] secret: ALICE-ONLY data (ds-42)
[payload] can I see the rest of the RSE?  ls: /rse: No such file or directory

# quota freed only on Workload deletion:
cpu total "0", memory total "0"
```

## Cleanup

```bash
kubectl delete pod --all -n default --grace-period=0
kubectl delete workload --all -n default
kubectl delete -f 01-queues.yaml
kubectl delete -f https://github.com/kubernetes-sigs/kueue/releases/download/v0.10.2/manifests.yaml
# Assuming this is run via kind, use the following docker exec, otherwise run these by hand:
docker exec kind-control-plane rm -rf /mnt/rse08
```

## Limitations

### What this proves or doesn't prove

Proves: late-binding in a k8s Kueue environment, enabling containment view-based isolation (e.g. subPath).

Not yet measured: the hand-off race under adversarial load (a busy-loop tenant hammering
freed capacity on a multi-node cluster). The single-node kind PoC can't evaluate this meaningfully.

It also doesn't prove how a condor_startd would fit exactly.
Although intuitively, the pilot factory would create the pilots as usual, and the startds could run and advertise the configured capacity while consuming almost nothing, and they could then orchestrate the hold/hand-off,recycle.

### Room for improvement

This is just a PoC but it could be implemented as a controller (off-tree, not a Kueue fork).

Even if we consider this controller implementation, the controller would behandling the size/fit check and seat capacity check.
This is because we can't attach an arbitrary, late-defined pod to an already-admitted Workload through Kueue itself:
its plain-pod integration couples pods to a Workload by identity (role-hash over the pod spec, image included), so a placeholder can never be replaced by a differently-specced payload.
We therefore keep our pods out of Kueue's sight (our own label, not kueue.x-k8s.io/queue-name) and re-implement, outside Kueue (in the poc/controller), what it would otherwise do for us: gating, the fit/seat check, and flavor node-selector stamping.
This duplication that grows with every Kueue feature that touches pods at admission time (multiple flavors, admission checks, topology-aware scheduling).

If this is something we'd like to carry forward, we could consider making an upstream contribution:
A small KEP would suggest the necessary changes to keep these in Kueue natively: Add an existing pod webhook a claim label (kueue.x-k8s.io/workload-name) that attaches a pod to an admitted Workload by fit (matching resources) instead of identity (role-hash).
Enforcement then lives in Kueue, the attached pods become first-class Kueue-managed pods (preemption, waitForPodsReady, status and metrics all apply), and the dedicated controller that duplicates Kueue logic would disappear.

## FAQ

### Cast of characters (why are there so many `pause` images, and what purpose do they have?)

The `pause` image shows up in three places only because it's the cheapest
"do-nothing" container, but those three objects have nothing to do with each other:

| Where | What it is | Does it run? | Is it ever replaced by another pod? |
|---|---|---|---|
| `02-claimable-workload.yaml` Workload's "shape" container | **Not a pod**: A `PodTemplateSpec` embedded in the Workload as data, carrying the 500m/256Mi numbers for quota arithmetic. The image field exists only because the embedded template schema requires syntactically complete containers. | **Never.** Nothing instantiates it. | No. It's a description, it outlives all pods. |
| `03-blocker-job.yaml` | An ordinary Kueue-managed Job playing "**some other tenant**", used once to fill the quota and prove our Workload queues behind it. Not part of the mechanism. | Yes (until deleted). | Not ours to replace. |
| `04-holder-pod.yaml` "holder" | **The holding mechanism.** Created by us *after* admission. When in "Running" state, it converts "quota admitted" (ledger) into "capacity physically held on node W" (bin-packed reality). | Yes. | **Yes. It will be replaced by the real payload.** |

