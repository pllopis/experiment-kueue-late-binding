#!/usr/bin/env bash
# attachctl.sh is a proof-of-concept script to try manually.
# In practice this could be implemented in a controller via webhook+controller pattern,
# where at ppod creation time this logic would do the gate injection, sanity checks
# (that it fits within the resource allocation, and that there's enough available pods = "seat" availability)
#
# Usage:
#   attachctl.sh attach  <workload> <pod>            # fit-check + stamp + ungate
#   attachctl.sh handoff <workload> <holder> <pod>   # pin to holder's node, delete
#                                                    # holder, attach payload
set -euo pipefail
CTX="" # Optionally set the --context option that points to a non-default context
NS="-n default" # Namespace option (default for an isolated kind cluster is fine)
GATE="late-binding.io/attach"

die() { echo "attachctl: DENIED: $*" >&2; exit 1; }

# --- unit normalization -------------------------------------------------------
cpu_millis() {  # "500m" -> 500 ; "2" -> 2000
  local v="$1"
  if [[ "$v" == *m ]]; then echo "${v%m}"; else echo $(( ${v} * 1000 )); fi
}
mem_bytes() {   # supports Ki/Mi/Gi and plain bytes
  local v="$1"
  case "$v" in
    *Gi) echo $(( ${v%Gi} * 1024*1024*1024 ));;
    *Mi) echo $(( ${v%Mi} * 1024*1024 ));;
    *Ki) echo $(( ${v%Ki} * 1024 ));;
    *)   echo "$v";;
  esac
}

# --- the FIT CHECK: pod effective requests <= admitted podset shape -----------
fit_check() {
  local wl="$1" pod="$2" exclude="${3:-}"   # exclude: outgoing holder during hand-off

  # 1. The Workload must be admitted (quota granted through the queue).
  local admitted
  admitted=$(kubectl $CTX $NS get workload "$wl" \
    -o jsonpath='{.status.conditions[?(@.type=="Admitted")].status}')
  [[ "$admitted" == "True" ]] || die "workload $wl is not Admitted (state: ${admitted:-none})"

  # 2. Read the admitted shape (podset 0) from the Workload spec.
  # This is just a sanity check, usually we would only try this step if condor has assigned a workload that fits the advertised slot(the workload).
  local shape_cpu shape_mem count
  shape_cpu=$(kubectl $CTX $NS get workload "$wl" \
    -o jsonpath='{.spec.podSets[0].template.spec.containers[0].resources.requests.cpu}')
  shape_mem=$(kubectl $CTX $NS get workload "$wl" \
    -o jsonpath='{.spec.podSets[0].template.spec.containers[0].resources.requests.memory}')
  count=$(kubectl $CTX $NS get workload "$wl" -o jsonpath='{.spec.podSets[0].count}')

  # 3. Seat accounting: attached = our-labelled, non-terminated pods minus this one.
  local attached
  attached=$(kubectl $CTX $NS get pods \
    -l "late-binding.io/claims-workload=$wl" --no-headers 2>/dev/null \
    | awk -v me="$pod" -v ex="$exclude" \
        '$1!=me && $1!=ex && $3!="Succeeded" && $3!="Failed" {n++} END {print n+0}')
  (( attached < count )) || die "no free seat ($attached/$count in use)"

  # 4. Pod effective requests (PoC: single-container pods; production: full formula).
  local pod_cpu pod_mem
  pod_cpu=$(kubectl $CTX $NS get pod "$pod" \
    -o jsonpath='{.spec.containers[0].resources.requests.cpu}')
  pod_mem=$(kubectl $CTX $NS get pod "$pod" \
    -o jsonpath='{.spec.containers[0].resources.requests.memory}')

  (( $(cpu_millis "$pod_cpu") <= $(cpu_millis "$shape_cpu") )) \
    || die "cpu request $pod_cpu exceeds shape $shape_cpu"
  (( $(mem_bytes "$pod_mem") <= $(mem_bytes "$shape_mem") )) \
    || die "memory request $pod_mem exceeds shape $shape_mem"

  echo "attachctl: FIT OK: $pod ($pod_cpu/$pod_mem) <= shape ($shape_cpu/$shape_mem), seat $((attached+1))/$count"
}

# --- flavor stamping: copy the admitted flavor's nodeLabels onto the pod ------
stamp_flavor() {
  local wl="$1" pod="$2"
  local flavor
  flavor=$(kubectl $CTX $NS get workload "$wl" \
    -o jsonpath='{.status.admission.podSetAssignments[0].flavors.cpu}')
  local labels
  labels=$(kubectl $CTX get resourceflavor "$flavor" -o jsonpath='{.spec.nodeLabels}')
  if [[ -n "$labels" && "$labels" != "null" && "$labels" != "{}" ]]; then
    kubectl $CTX $NS patch pod "$pod" --type merge -p "{\"spec\":{\"nodeSelector\":$labels}}"
    echo "attachctl: stamped flavor '$flavor' nodeLabels: $labels"
  else
    echo "attachctl: flavor '$flavor' has no nodeLabels to stamp"
  fi
}

ungate() {
  local pod="$1"
  kubectl $CTX $NS patch pod "$pod" --type json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/schedulingGates\",\"value\":[]}]" >/dev/null
  echo "attachctl: ungated $pod"
}

cmd_attach() {
  local wl="$1" pod="$2"
  fit_check "$wl" "$pod"
  stamp_flavor "$wl" "$pod"
  ungate "$pod"
}

cmd_handoff() {
  local wl="$1" holder="$2" pod="$3"
  fit_check "$wl" "$pod" "$holder"   # the outgoing holder's seat is the one we take
  stamp_flavor "$wl" "$pod"

  # Pin the payload to the holder's node WHILE STILL GATED (mutable scheduling
  # directives allow adding nodeSelector to gated pods).
  local node
  node=$(kubectl $CTX $NS get pod "$holder" -o jsonpath='{.spec.nodeName}')
  kubectl $CTX $NS patch pod "$pod" --type merge \
    -p "{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$node\"}}}"
  echo "attachctl: pinned $pod to node $node (holder's node)"

  local t0 t1
  t0=$(date +%s%N)
  kubectl $CTX $NS delete pod "$holder" --grace-period=0 --wait=false >/dev/null 2>&1
  echo "attachctl: holder $holder deleted"
  ungate "$pod"
  # time until Running
  until [[ "$(kubectl $CTX $NS get pod "$pod" -o jsonpath='{.status.phase}')" == "Running" ]]; do
    sleep 0.2
  done
  t1=$(date +%s%N)
  echo "attachctl: HAND-OFF COMPLETE: $pod Running $(( (t1-t0)/1000000 )) ms after holder deletion"
}

case "${1:-}" in
  attach)  cmd_attach  "$2" "$3";;
  handoff) cmd_handoff "$2" "$3" "$4";;
  *) echo "usage: $0 attach <workload> <pod> | handoff <workload> <holder> <pod>"; exit 2;;
esac
