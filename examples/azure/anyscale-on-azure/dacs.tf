###############################################################################
# DACS – distributed accelerator for cloud storage (opt-in preview)
#
# Installs the managed AKS extension only; no Cache resource or client. The
# on-demand CPU pool (aks.tf) is labeled for DACS when enable_dacs is true.
#
# The 1.35+ precondition reads the cluster's actual version. This example does
# not pin kubernetes_version, so it inherits the AKS regional default. If DACS
# is enabled in the same apply that creates the cluster, the version is unknown
# at plan time and the check runs at apply time, after the cluster exists. Use
# the staged flow in DACS.md (base stack first, then enable_dacs) to fail early.
###############################################################################
locals {
  dacs_aks_version = split(".", azurerm_kubernetes_cluster.aks.kubernetes_version)
}

resource "azurerm_kubernetes_cluster_extension" "dacs" {
  count = var.enable_dacs ? 1 : 0

  name              = "distributedaccelerator"
  cluster_id        = azurerm_kubernetes_cluster.aks.id
  extension_type    = "microsoft.distributedaccelerator"
  release_namespace = "kube-system"
  version           = var.dacs_extension_version

  configuration_settings = {
    "cacheServerPrereq.tolerations[0].key"      = "node.anyscale.com/capacity-type"
    "cacheServerPrereq.tolerations[0].operator" = "Equal"
    "cacheServerPrereq.tolerations[0].value"    = "ON_DEMAND"
    "cacheServerPrereq.tolerations[0].effect"   = "NoSchedule"
  }

  lifecycle {
    precondition {
      condition = (
        tonumber(local.dacs_aks_version[0]) > 1 ||
        (tonumber(local.dacs_aks_version[0]) == 1 && tonumber(local.dacs_aks_version[1]) >= 35)
      )
      error_message = "DACS requires AKS Kubernetes 1.35 or later. Upgrade the cluster or set enable_dacs=false."
    }
  }

  timeouts {
    create = "30m"
    delete = "30m"
  }

  depends_on = [azurerm_kubernetes_cluster_node_pool.ondemand_cpu]
}
