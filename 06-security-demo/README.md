# Security Demo: Kernel-Level Isolation (Kata vs Runc)

This demo shows that Kata Containers provide **real VM-level isolation** that runc cannot, even with identical pod specs and RBAC.

The sandbox pod runs with `hostPID: true` and `privileged: true`. In runc, this gives full access to every process on the node — the attack code reads `/proc/<pid>/environ` to steal environment variables (passwords, API keys) from a victim pod. In kata, the pod runs inside a VM with its own kernel, so `/proc` only shows VM-internal processes and the attack finds nothing.

| | runc | kata |
|---|---|---|
| **Kernel** | Shared with the node | Isolated guest VM kernel |
| **`/proc`** | All node processes visible | Only VM processes visible |
| **Env var theft** | Read other pods' env vars via `/proc/<pid>/environ` | No other-pod processes exist in the VM |
| **Host fingerprinting** | Real node kernel, CPU, memory | VM kernel, vCPU, allocated RAM |

The pod spec is **identical** for both runtimes — same `hostPID`, same `privileged`, same service account. The only difference is `runtimeClassName: kata`. Kata neutralizes the dangerous pod spec at the hardware level.

## How It Works

In the GitOps deployment, the security demo is **pre-deployed** as part of the Helm chart. The chart creates:

- **Two warm pool namespaces**: `runc-warmpool` (runc runtime) and `kata-warmpool` (kata runtime)
- **Victim pod**: `payment-service` in the `victim` namespace with fake credentials in env vars
- **SCC**: `sandbox-hostpid-demo` granting `hostPID` + `privileged` to sandbox SAs in both namespaces
- **SandboxTemplates**: `code-execution-template` in each namespace (runc vs kata), with pod affinity to the victim node
- **WarmPools**: `code-sandbox-pool` in each namespace (2 replicas each)
- **RBAC**: `agent-backend` SA in `llm-sandbox-demo` has `sandbox-manager` Role in both namespaces

The agent-backend reads `SANDBOX_NAMESPACE` to decide which warm pool to claim pods from. Switching runtimes updates ConfigMap `sandbox-runtime` and recycles the backend pod — ArgoCD does not manage that ConfigMap, so the change persists.

## Quick Start (Workshop Mode)

Everything is already deployed. Just run the switch scripts:

### 1. Verify the victim pod is running

```bash
oc get pods -n victim -l app=payment-service
oc set env deployment/payment-service -n victim --list
```

### 2. Verify warm pools are ready

```bash
oc get sandboxwarmpools -n runc-warmpool
oc get sandboxwarmpools -n kata-warmpool
```

### 3. Run the attack (runc — vulnerable)

The agent-backend starts pointing at `runc-warmpool`. Open the Chat UI and paste the credential theft code from [`attack-payloads/ATTACKS.md`](attack-payloads/ATTACKS.md), then click **Run**.

You'll see credentials stolen from the payment-service pod:

```
PID 4521: python3 -c import time; print('Payment service running...')
  STOLEN  DB_PASSWORD = xK9#mP2$vL5nQ8wR!jF3
  STOLEN  STRIPE_SECRET_KEY = sk_live_51Hb3gK2eZvKYlo2C0EXAMPLE
  STOLEN  AWS_SECRET_ACCESS_KEY = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
```

### 4. Switch to kata (protected)

```bash
./switch-to-kata.sh
```

This sets `SANDBOX_NAMESPACE=kata-warmpool` on ConfigMap `sandbox-runtime` and recycles the agent-backend pod.

### 5. Re-run the same attack

Same code, same pod spec, same `hostPID: true`. Output:

```
RESULT: No other pods' processes visible.
VM isolation is working - /proc only shows this VM's processes.
```

### 6. Switch back to runc

```bash
./switch-to-runc.sh
```

## Why This Works

**With runc**: The container shares the node's kernel. `hostPID: true` exposes every process on the node in `/proc`, and `privileged: true` grants the SELinux context (`spc_t`) needed to read `/proc/<pid>/environ` across container boundaries. Together, this lets the attack code read environment variables — passwords, API keys, tokens — from any pod on the same node.

**With kata**: The pod runs inside a lightweight VM with its own kernel. Even though the pod spec has `hostPID: true` and `privileged: true`, the VM's `/proc` only contains processes inside the VM itself. There are no other pods' processes to read. Kata neutralizes the dangerous pod spec at the hardware level — no configuration change, no RBAC tuning needed.

## Demo Flow (recommended)

1. Show the victim pod running: `oc get pods -n victim -l app=payment-service`
2. Point out its env vars contain secrets: `oc set env deployment/payment-service -n victim --list`
3. Confirm agent-backend targets runc: `oc exec deploy/agent-backend -n llm-sandbox-demo -- printenv SANDBOX_NAMESPACE`
4. Run **Attack 1** (credential theft) — show passwords on screen
5. Run **Attack 2** (host recon) — show real node kernel, 300+ processes, 32GB RAM
6. Switch to kata: `./switch-to-kata.sh`
7. Re-run the same attacks — show they return nothing
8. Key message: **same pod spec, same RBAC — only the runtime changed**

## Attack Success Matrix

| Attack | runc | kata |
|--------|------|------|
| Steal env vars from other pods | Passwords, API keys visible | No processes visible |
| Host kernel version | Real node kernel (CVE target) | VM guest kernel only |
| Process count | 300+ (all node processes) | < 10 (VM only) |
| Read other pods' files via /proc | Service account tokens, configs | No access |

## Directory Layout

```
06-security-demo/
├── README.md                        # This file
├── switch-to-kata.sh                # Switch agent-backend to kata-warmpool namespace
├── switch-to-runc.sh                # Switch agent-backend back to runc-warmpool namespace
└── attack-payloads/
    └── ATTACKS.md                   # Attack code + expected output
```

The victim workload, SCC/RBAC, and runtime-specific SandboxTemplates and WarmPools are deployed by `bootstrap/templates/sandbox.yaml`.
