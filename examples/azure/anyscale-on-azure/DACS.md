# Optional DACS managed extension

Distributed accelerator for cloud storage (DACS) is a managed preview that caches Azure Blob reads. The integration is disabled by default and shares the existing on-demand CPU pool with Anyscale; it doesn't create a dedicated cache node pool. It installs the managed extension, not a Cache resource or an Anyscale client. Installing it doesn't make Ray or Anyscale storage reads use DACS automatically. Like the other components in this example, [dacs.tf](dacs.tf) declares its resource directly; it doesn't call a child module.

> **Caution:** The managed prerequisite DaemonSet can format local NVMe data disks on nodes labeled `dacs.azure.com/processing-unit=cpu`. Confirm those disks are dedicated to DACS before enabling the extension. DACS assumes a single trusted cluster; don't treat it as isolation for untrusted tenants.

Use AKS 1.35 or later in Azure public cloud. Terraform enforces this minimum before installing the DACS extension; the version constraint doesn't apply when DACS is disabled. This example doesn't pin `kubernetes_version`, so the cluster gets the AKS regional default; if you enable DACS in the same apply that creates the cluster, the check runs at apply time rather than plan time, which is one reason to enable DACS in a second apply. Set the existing `cpu_vm_size` input to a Linux size with local NVMe data disks, such as `Standard_L16s_v3`; the default `Standard_D8s_v5` has no local NVMe data disks. Check regional SKU availability, quota, and CPU, memory, disk, and network headroom for Ray and cache servers together. Choose the NVMe SKU before the base deployment when possible; changing an existing CPU pool's SKU can rotate nodes and requires a reviewed maintenance plan.

When DACS is enabled, Terraform labels the `cpu16` on-demand pool with `dacs.azure.com/processing-unit=cpu` and retains at least `dacs_min_cpu_nodes` shared nodes, defaulting to two. The pool keeps autoscaling enabled with its existing maximum of ten and retains `node.anyscale.com/capacity-type=ON_DEMAND:NoSchedule`. The extension waits for this pool update. Its configuration sets `cacheServerPrereq.tolerations[0]` to match that exact key, value, and effect. GPU and spot pools aren't labeled for DACS.

Co-location shares compute, not disk ownership: the selected local NVMe data disks must be dedicated to DACS. Confirm this before setting disk consent. No storage roles or Ray workload configuration are added. Keep the CPU minimum at least as large as the desired Cache server count; shared-pool scaling and node replacement can discard ephemeral cache contents and require new Blob reads.

## Cost and quota

With DACS enabled, the on-demand CPU pool stops scaling to zero: it keeps at least `dacs_min_cpu_nodes` (default 2) nodes running at all times. With `Standard_L16s_v3` that is 32 vCPU of always-on capacity, billed whether or not Ray work is scheduled. Tear evaluation deployments down when you're done.

L-series sizes use the **LSv3 family** vCPU quota, which is 0 by default in many subscriptions, and some subscriptions are restricted from the SKU in some regions. Check both before you start:

```bash
az vm list-usage --location eastus2 --query "[?contains(name.value,'LSv3')]" --output table
az vm list-skus \
  --location eastus2 \
  --resource-type virtualMachines \
  --size Standard_L16s_v3 \
  --all \
  --query "[?name=='Standard_L16s_v3'].{name:name,restrictions:restrictions}" \
  --output json
```

Replace `eastus2` with your target region. Stop if no SKU record is returned (`[]`). Check the returned location and zone restrictions before deploying. An empty restrictions list doesn't guarantee sufficient quota or available capacity.

Request roughly double the steady-state vCPU (for example 64 for two `Standard_L16s_v3` nodes) so that a pool rotation and some autoscaling have room. `cpu_vm_size` also sets the spot CPU pool's size; spot nodes draw from the separate spot vCPU quota.

## Enable

First deploy the base Anyscale stack with `enable_dacs=false` (the default) by following [Deploy](README.md#deploy). Once that apply completes, use the Azure CLI `k8s-extension` extension to verify the versions available for the created cluster:

```bash
az k8s-extension extension-types list-versions-by-cluster \
  --subscription <azure_subscription_id> \
  --resource-group "$(terraform output -raw azure_resource_group_name)" \
  --cluster-name "$(terraform output -raw azure_aks_cluster_name)" \
  --cluster-type managedClusters --extension-type microsoft.distributedaccelerator
```

After you verify the extension version and review the disk-preparation, access, capacity, and cost requirements, opt in:

```hcl
enable_dacs               = true
dacs_nvme_disks_confirmed = true
cpu_vm_size               = "Standard_L16s_v3"
dacs_min_cpu_nodes        = 2
dacs_extension_version    = "0.1.0"
```

Review and apply the shared CPU-pool changes and extension. The plan must not add a dedicated cache pool or remove the Anyscale capacity taint:

```bash
terraform init
terraform validate
terraform plan -out=reviewed.tfplan
terraform apply reviewed.tfplan
```

Protect plan/state files and keep provider installations outside synced workspaces. Never set disk confirmation merely to make a plan pass. This full-stack example creates AKS and Anyscale resources; matching the names of an existing cluster doesn't adopt it. For an existing deployment, manage only the extension in a separate root with its existing AKS resource ID and the same prerequisite configuration settings. Keep pool labels, capacity, and taints in the owning infrastructure configuration; preserve its other labels. No DACS helper module is required.

The extension uses name `distributedaccelerator`, type `microsoft.distributedaccelerator`, namespace `kube-system`, and a pinned version. Changing the version forces extension replacement in AzureRM; review upgrades separately and remove dependent Cache resources first. Don't install another controller, prerequisite chart, or Arc connection.

## Verify

After apply, require ARM state `Succeeded`, record `currentVersion`, and verify `deployment/dacs-manager`, the Cache CRD, and `daemonset/dacs-prereq`. Confirm that the deployed DaemonSet contains the matching on-demand toleration. Require a Ready prerequisite pod on every labeled on-demand CPU node and a desired count equal to the current labeled-node count, not just the configured minimum; verify the mount at `/var/lib/ssd/cacheserver` on each node. A zero-desired DaemonSet isn't a pass. The nullable outputs `dacs_extension_resource_id` and `dacs_current_version` report the extension ID and Azure-reported installed version.

## Create a Cache

Provision a Cache in a separate stage after its CRD exists. Prerequisite tolerations aren't inherited by cache-server pods: configure the matching entry in `Cache.spec.tolerations` as well. An authorized administrator must first verify that the installed managed CRD exposes this field:

```bash
kubectl explain cache.spec.tolerations --api-version=storage.azure.com/v1
```

If that field isn't available, stop and use the supported managed-release upgrade path; don't assume the API preserves an unsupported field or edit the managed Helm release directly. After creating a `dacs-cache-system` namespace, a small two-server evaluation Cache can use:

```yaml
apiVersion: storage.azure.com/v1
kind: Cache
metadata:
  name: anyscale-cache
  namespace: dacs-cache-system
spec:
  scaling:
    static:
      numServers: 2
  serverSizeInGB: 64
  serverThreads: 8
  cpuLimit: 2
  memoryLimitMB: 4096
  nodeSelectorKey: dacs.azure.com/processing-unit
  nodeSelectorValue: cpu
  tolerations:
    - key: node.anyscale.com/capacity-type
      operator: Equal
      value: ON_DEMAND
      effect: NoSchedule
  storage:
    hostPath:
      nodeCacheFolderPath: /var/lib/ssd/cacheserver
```

## Use DACS from Anyscale

Application integration is separate from Terraform provisioning. Follow the [DACS quickstart](https://learn.microsoft.com/en-us/azure/storage/container-storage/distributed-accelerator-for-cloud-storage-quickstart) for client installation, a runnable Python read example, and cache-path verification. Adapt the example to your Anyscale Ray task or actor using Anyscale Workload Identity.

For a native DACS client inside an Anyscale Ray pod, preserve the injected `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and `AZURE_FEDERATED_TOKEN_FILE` and use the client's Azure Identity SDK authentication path. Set `CACHE_DISCOVERY_URL` and `CACHE_SERVER_PORT` for the Cache. Don't replace the Anyscale workload identity with the standalone quickstart's kubelet identity or force `MSI_ENDPOINT` and `MSI_SECRET` while using workload identity. The workload identity needs Blob read access to the application-data container; keep any additional data-role assignment scoped to that container.

These are evaluation settings, not workload presets. Adjust the count and limits for free CPU, memory, and NVMe capacity alongside Ray workloads; the quickstart's three-server example requires three eligible nodes. Plan any Terraform Kubernetes manifest resource only after CRD establishment. Verify that the Cache and server pods preserve the requested toleration. Before claiming application integration, use an approved client/image and require checksum-valid reads, positive client cache hits, and increasing successful server Download counters. Faster reads alone can result from Blob fallback. Configuration acceptance or chart rendering alone doesn't establish managed propagation or taint-aware scheduler/scaler correctness for the selected release.

## Disable and tear down

Delete dependent Cache resources while the controller still runs before disabling DACS or destroying its resources. Setting `enable_dacs=false` removes the extension and DACS pool label and restores the on-demand CPU minimum to zero; it doesn't delete the shared CPU pool or change its configured SKU or taint. Cache data on local NVMe is ephemeral, and removing the extension alone doesn't securely erase it. See the [DACS managed quickstart](https://learn.microsoft.com/azure/storage/container-storage/distributed-accelerator-for-cloud-storage-quickstart) for current requirements and verification. This Terraform example targets the underlying extension resource; it doesn't establish official Terraform support or production readiness for the preview.
