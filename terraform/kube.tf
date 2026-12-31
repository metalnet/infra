terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.127.0"
    }
    talos = {
      source  = "siderolabs/talos"
      version = "0.12.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
  }
}

variable "pm_pass" {
  type      = string
  sensitive = true
}

variable "nodes" {
  description = "List of nodes and their configurations."
  type = list(object({
    hostname = string
    nodename = string
    # CPU cores, and the CPU usage limit (Proxmox cpulimit; 0 = no limit).
    cores     = number
    cpu_limit = number
    memory    = number
    ip        = string
    mac       = string
    # Optional Proxmox start/shutdown order (qm set --startup). Omitted means
    # no explicit order; order counts from 0 (lower starts first), up_delay is
    # the wait in seconds before the next VM is started, down_delay is the
    # shutdown timeout in seconds.
    startup = optional(object({
      order      = optional(number, -1)
      up_delay   = optional(number, -1)
      down_delay = optional(number, -1)
    }))
  }))
}

variable "talos_version" {
  type = string
}

variable "talos_image_factory_id" {
  type = string
}

variable "kubernetes_version" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "cluster_ip" {
  type = string
}

provider "proxmox" {
  endpoint = "https://proxmox.kube.metalnet.org"
  username = "root@pam"
  password = var.pm_pass
}

resource "proxmox_download_file" "talos_image" {
  for_each                = { for node in var.nodes : node.nodename => node }
  node_name               = each.value.hostname
  content_type            = "iso"
  datastore_id            = "local"
  url                     = "https://factory.talos.dev/image/${var.talos_image_factory_id}/v${var.talos_version}/metal-amd64.iso"
  file_name               = "talos-v${var.talos_version}-metal-amd64.iso"
  overwrite               = false
}

resource "proxmox_virtual_environment_vm" "talos" {
  for_each        = { for node in var.nodes : node.nodename => node }
  depends_on      = [proxmox_download_file.talos_image]
  name            = each.key
  node_name       = each.value.hostname
  vm_id           = 300 + index(var.nodes, each.value)
  agent {
    enabled = true
    wait_for_ip {
      ipv4 = true
    }
  }
  stop_on_destroy = true
  machine         = "q35"
  bios            = "ovmf"
  cpu {
    cores = each.value.cores
    limit = each.value.cpu_limit
    type  = "host"
  }
  dynamic "startup" {
    for_each = (
      each.value.startup != null &&
      (each.value.startup.order >= 0 || each.value.startup.up_delay >= 0 || each.value.startup.down_delay >= 0)
    ) ? [each.value.startup] : []
    content {
      order      = startup.value.order
      up_delay   = startup.value.up_delay
      down_delay = startup.value.down_delay
    }
  }
  memory {
    dedicated = each.value.memory
    floating  = 0
  }
  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 100
    discard      = "on"
    ssd          = "true"
  }
  disk {
    datastore_id = "local-lvm"
    interface    = "scsi1"
    size         = 100
    discard      = "on"
    ssd          = "true"
  }
  cdrom {
    interface = "ide2"
    file_id   = "local:iso/talos-v${var.talos_version}-metal-amd64.iso"
  }
  efi_disk {
    datastore_id = "local-lvm"
    type         = "4m"
  }
  network_device {
    bridge       = "vmbr0"
    mac_address  = each.value.mac
    vlan_id      = "10"
  }
  operating_system {
    type = "l26"
  }
}

locals {
  #node_ips = [for vm in proxmox_virtual_environment_vm.talos : vm.ipv4_addresses[7][0]]
  node_ips = [for node in var.nodes : node.ip]
  cluster_endpoint = "https://${var.cluster_ip}:6443"
  install_image = "factory.talos.dev/installer/${var.talos_image_factory_id}:v${var.talos_version}"
}

resource "talos_machine_secrets" "machine_secrets" {
  talos_version = "v${var.talos_version}"
}

data "talos_client_configuration" "client_config" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.machine_secrets.client_configuration
  endpoints            = local.node_ips
  nodes                = local.node_ips
}

data "talos_machine_configuration" "control_machine_config" {
  cluster_name       = var.cluster_name
  cluster_endpoint   = local.cluster_endpoint
  machine_type       = "controlplane"
  machine_secrets    = talos_machine_secrets.machine_secrets.machine_secrets
  kubernetes_version = "v${var.kubernetes_version}"
  talos_version      = "v${var.talos_version}"

  # Preserve live custom Talos settings using provider-documented YAML patches.
  config_patches = [
    yamlencode({
      version = "v1alpha1"
      cluster = {
        etcd = {
          extraArgs = {
            "listen-metrics-urls" = "http://0.0.0.0:2381"
          }
        }
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeNodeConfig"
      labels = {
        "node.kubernetes.io/exclude-from-external-load-balancers" = {
          "$patch" = "delete"
        }
      }
      taints = {
        "node-role.kubernetes.io/control-plane" = {
          "$patch" = "delete"
        }
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeControllerManagerConfig"
      extraArgs  = { "bind-address" = "0.0.0.0" }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeSchedulerConfig"
      extraArgs  = { "bind-address" = "0.0.0.0" }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "Layer2VIPConfig"
      name       = "192.168.10.55"
      link       = "ens18"
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "TimeSyncConfig"
      ntp = {
        servers = ["time.cloudflare.com"]
        useNTS  = false
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KernelModuleConfig"
      name       = "drbd"
      parameters = ["usermode_helper=disabled"]
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KernelModuleConfig"
      name       = "drbd_transport_tcp"
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KernelModuleConfig"
      name       = "dm-thin-pool"
    }),
  ]
}

resource "talos_machine_configuration_apply" "control_machine_config_apply" {
  for_each                    = { for ip in local.node_ips : ip => ip }
  depends_on                  = [proxmox_virtual_environment_vm.talos]
  client_configuration        = talos_machine_secrets.machine_secrets.client_configuration
  machine_configuration_input = data.talos_machine_configuration.control_machine_config.machine_configuration
  node                        = each.key
}

resource "talos_machine_bootstrap" "bootstrap" {
  depends_on           = [talos_machine_configuration_apply.control_machine_config_apply]
  client_configuration = talos_machine_secrets.machine_secrets.client_configuration
  node                 = local.node_ips[0]
  endpoint             = local.node_ips[0]
}

resource "talos_cluster_kubeconfig" "kubeconfig" {
  depends_on           = [talos_machine_bootstrap.bootstrap]
  client_configuration = talos_machine_secrets.machine_secrets.client_configuration
  node                 = var.cluster_ip
}

provider "kubernetes" {
  host                   = local.cluster_endpoint
  cluster_ca_certificate = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.ca_certificate)
  client_key             = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.client_key)
  client_certificate     = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.client_certificate)
}

provider "helm" {
  kubernetes = {
    host                   = local.cluster_endpoint
    cluster_ca_certificate = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.ca_certificate)
    client_key             = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.client_key)
    client_certificate     = base64decode(talos_cluster_kubeconfig.kubeconfig.kubernetes_client_configuration.client_certificate)
  }
}

resource "kubernetes_namespace_v1" "argocd" {
  metadata {
    name = "argocd"
  }
}

resource "helm_release" "argocd" {
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = "10.20.14"
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name

  values = [
    "${file("argocd-values.yaml")}"
  ]
}

resource "kubernetes_manifest" "argocd-root" {
  depends_on = [helm_release.argocd]
  manifest = {
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name      = "root-bootstrap"
      namespace = "argocd"
    }
    spec = {
      project = "default"
      source = {
        repoURL        = "https://github.com/metalnet/infra.git"
        targetRevision = "HEAD"
        path           = "kube"
      }
      destination = {
        server    = "https://kubernetes.default.svc"
        namespace = "argocd"
      }
      syncPolicy = {
        automated = {
          prune    = true
          selfHeal = true
          enabled  = true
        }
      }
    }
  }
}

data "kubernetes_secret_v1" "existing" {
  metadata {
    name      = "argocd-initial-admin-secret"
    namespace = "argocd"
  }
}

output "argocd_password" {
  value     = data.kubernetes_secret_v1.existing.data["password"]
  sensitive = true
}

output "talosconfig" {
  value     = data.talos_client_configuration.client_config.talos_config
  sensitive = true
}

output "kubeconfig" {
  value     = resource.talos_cluster_kubeconfig.kubeconfig.kubeconfig_raw
  sensitive = true
}
