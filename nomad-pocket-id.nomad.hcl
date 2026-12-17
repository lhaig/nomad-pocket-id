# The "pocket-id" job runs a single Pocket ID instance, an OpenID Connect
# provider that signs users in with passkeys.
#
# For more information on Pocket ID, refer to:
#
#     https://pocket-id.org/docs
#
# Passkeys only work over HTTPS on the address in APP_URL, so run Pocket ID
# behind a TLS-terminating proxy such as Traefik (see traefik_host).
#
# Secrets are read from a Nomad Variable (see nomad_var_path). Required key:
# encryption_key. Required when postgres_host is set: postgres_user and
# postgres_password. Optional key: maxmind_license_key.

variable "datacenters" {
  description = "List of datacenters to deploy to"
  type        = list(string)
  default     = ["dc1"]
}

variable "pocket_id_version" {
  description = "Pocket ID image tag (ghcr.io/pocket-id/pocket-id)"
  type        = string
  default     = "v3.2.0"
}

variable "port" {
  description = "Host port to expose Pocket ID on (0 for dynamic)"
  type        = number
  default     = 0
}

variable "cpu" {
  description = "CPU allocation in MHz"
  type        = number
  default     = 200
}

variable "memory" {
  description = "Memory allocation in MB"
  type        = number
  default     = 256
}

variable "app_url" {
  description = "Public URL of Pocket ID without a path (used when traefik_host is empty)"
  type        = string
  default     = "http://localhost:1411"

  # Nomad has no regex function (can() would hide that and always fail), so
  # the URL is checked by splitting it on "/": scheme, empty, host, and at
  # most one more empty part for a trailing slash.
  validation {
    condition = (
      contains(["http:", "https:"], split("/", var.app_url)[0])
      && length(split("/", var.app_url)) >= 3
      && length(split("/", var.app_url)) <= 4
      && try(split("/", var.app_url)[1], "x") == ""
      && try(split("/", var.app_url)[2], "") != ""
      && try(split("/", var.app_url)[3], "") == ""
    )
    error_message = "The app_url must be an http or https URL without a path."
  }
}

variable "traefik_host" {
  description = "Hostname for Traefik routing (empty to disable Traefik tags). Sets APP_URL to https://<traefik_host>"
  type        = string
  default     = ""
}

variable "traefik_entrypoint" {
  description = "Traefik entrypoint to attach the router to"
  type        = string
  default     = "https"
}

variable "trust_proxy" {
  description = "TRUST_PROXY value: true, false, or a comma-separated list of proxy IPs and CIDR ranges. Empty means true with traefik_host and false without"
  type        = string
  default     = ""
}

variable "volume_type" {
  description = "Storage type for /app/data: bind, host or csi"
  type        = string
  default     = "bind"

  validation {
    condition     = contains(["bind", "host", "csi"], var.volume_type)
    error_message = "The volume_type must be bind, host or csi."
  }
}

variable "host_data_path" {
  description = "Host path for Pocket ID data (bind mode, must be owned by uid 65532)"
  type        = string
  default     = "/opt/pocket-id/data"
}

variable "bind_node" {
  description = "Node name to pin the allocation to (bind mode only). Without it a reschedule starts with empty data"
  type        = string
  default     = ""
}

variable "volume_source" {
  description = "Nomad volume name (host and csi modes)"
  type        = string
  default     = "pocket-id-data"
}

variable "csi_access_mode" {
  description = "CSI access mode (csi mode)"
  type        = string
  default     = "single-node-writer"
}

variable "csi_attachment_mode" {
  description = "CSI attachment mode (csi mode)"
  type        = string
  default     = "file-system"
}

variable "postgres_host" {
  description = "PostgreSQL host (empty to use SQLite in /app/data)"
  type        = string
  default     = ""
}

variable "postgres_port" {
  description = "PostgreSQL port"
  type        = number
  default     = 5432
}

variable "postgres_database" {
  description = "PostgreSQL database name"
  type        = string
  default     = "pocket_id"
}

variable "postgres_sslmode" {
  description = "PostgreSQL sslmode (disable, require, verify-ca or verify-full)"
  type        = string
  default     = "disable"
}

variable "extra_env" {
  description = "Additional environment variables for Pocket ID, such as SMTP or LDAP settings (no secrets)"
  type        = map(string)
  default     = {}
}

variable "nomad_var_path" {
  description = "Nomad Variable path holding the secrets"
  type        = string
  default     = "nomad/jobs/pocket-id"
}

variable "service_provider" {
  description = "Service discovery provider (nomad or consul)"
  type        = string
  default     = "nomad"
}

locals {
  use_traefik = var.traefik_host != ""
  use_pg      = var.postgres_host != ""
  app_url     = local.use_traefik ? "https://${var.traefik_host}" : trimsuffix(var.app_url, "/")
  trust_proxy = var.trust_proxy != "" ? var.trust_proxy : (local.use_traefik ? "true" : "false")
}

job "pocket-id" {
  datacenters = var.datacenters
  type        = "service"

  # For more information and examples on the "update" block, refer to:
  #
  #     https://developer.hashicorp.com/nomad/docs/job-specification/update
  #
  update {
    max_parallel      = 1
    min_healthy_time  = "10s"
    healthy_deadline  = "3m"
    progress_deadline = "10m"
    # Pocket ID migrates its database forward on start and refuses to run on
    # a newer schema, so reverting to the previous version would not start.
    auto_revert = false
  }

  migrate {
    max_parallel     = 1
    health_check     = "checks"
    min_healthy_time = "10s"
    healthy_deadline = "3m"
  }

  ui {
    description = "Pocket ID - OIDC provider with passkeys"
    link {
      label = "Pocket ID documentation"
      url   = "https://pocket-id.org/docs"
    }
  }

  group "pocket-id" {
    count = 1

    # Pocket ID reports draining on /healthz once told to stop. The delay
    # lets Traefik drop it from its routes first.
    shutdown_delay = "10s"

    restart {
      attempts = 3
      interval = "30m"
      delay    = "15s"
      mode     = "fail"
    }

    # A null static port is rejected by Nomad and Wander, so the static and
    # dynamic forms are two conditional blocks.
    network {
      mode = "bridge"

      dynamic "port" {
        for_each = var.port > 0 ? [1] : []
        labels   = ["http"]

        content {
          static = var.port
          to     = 1411
        }
      }

      dynamic "port" {
        for_each = var.port > 0 ? [] : [1]
        labels   = ["http"]

        content {
          to = 1411
        }
      }
    }

    # Bind mounts live on one node's disk. Pin the allocation to that node so
    # a reschedule never starts Pocket ID with an empty data directory.
    dynamic "constraint" {
      for_each = var.volume_type == "bind" && var.bind_node != "" ? [1] : []

      content {
        attribute = "$${node.unique.name}"
        value     = var.bind_node
      }
    }

    # Nomad host and CSI volumes are declared at group level. Bind mode uses
    # a Docker volume on the task instead.
    dynamic "volume" {
      for_each = var.volume_type == "host" ? [1] : []
      labels   = ["pocket-id-data"]

      content {
        type      = "host"
        source    = var.volume_source
        read_only = false
      }
    }

    dynamic "volume" {
      for_each = var.volume_type == "csi" ? [1] : []
      labels   = ["pocket-id-data"]

      content {
        type            = "csi"
        source          = var.volume_source
        read_only       = false
        attachment_mode = var.csi_attachment_mode
        access_mode     = var.csi_access_mode
      }
    }

    # For more information and examples on the "service" block, refer to:
    #
    #     https://developer.hashicorp.com/nomad/docs/job-specification/service
    #
    service {
      name     = "pocket-id"
      port     = "http"
      provider = var.service_provider

      tags = flatten([
        ["pocket-id", "oidc"],
        local.use_traefik ? [
          "traefik.enable=true",
          "traefik.http.routers.pocket-id.rule=Host(`${var.traefik_host}`)",
          "traefik.http.routers.pocket-id.entrypoints=${var.traefik_entrypoint}",
          "traefik.http.routers.pocket-id.tls=true",
        ] : [],
      ])

      check {
        name     = "healthz"
        type     = "http"
        path     = "/healthz"
        interval = "15s"
        timeout  = "5s"

        check_restart {
          limit = 3
          grace = "60s"
        }
      }
    }

    task "pocket-id" {
      driver = "docker"

      config {
        image          = "ghcr.io/pocket-id/pocket-id:${var.pocket_id_version}"
        ports          = ["http"]
        auth_soft_fail = true

        volumes = var.volume_type == "bind" ? ["${var.host_data_path}:/app/data"] : []
      }

      dynamic "volume_mount" {
        for_each = var.volume_type == "bind" ? [] : [1]

        content {
          volume      = "pocket-id-data"
          destination = "/app/data"
          read_only   = false
        }
      }

      # Non-secret configuration. Without postgres_host Pocket ID keeps its
      # SQLite databases in /app/data.
      env = merge(
        var.extra_env,
        {
          APP_URL     = local.app_url
          PORT        = "1411"
          TRUST_PROXY = local.trust_proxy
        },
      )

      # Required secrets. error_on_missing_key fails the render when a key is
      # missing instead of writing <no value>. Values are written with toJSON
      # so characters such as # and quotes survive the env file parser. The
      # database user and password are URL-encoded for the connection string;
      # urlquery writes a space as +, which a URL user part does not decode,
      # so + is turned into %20 (a literal + is already %2B at that point).
      template {
        data = <<-EOT
{{ with nomadVar "${var.nomad_var_path}" }}
ENCRYPTION_KEY={{ .encryption_key | toJSON }}
%{if local.use_pg~}
DB_CONNECTION_STRING={{ printf "postgres://%s:%s@${var.postgres_host}:${var.postgres_port}/${var.postgres_database}?sslmode=${var.postgres_sslmode}" (.postgres_user | urlquery | replaceAll "+" "%20") (.postgres_password | urlquery | replaceAll "+" "%20") | toJSON }}
%{endif~}
{{ end }}
        EOT

        destination          = "secrets/pocket-id.env"
        env                  = true
        error_on_missing_key = true
      }

      # Optional secret in its own template: with error_on_missing_key even
      # "with .missing" would fail. Nomad Variable items are structs, so the
      # guard converts to a string with printf first.
      template {
        data = <<-EOT
{{ with nomadVar "${var.nomad_var_path}" }}{{ with printf "%s" .maxmind_license_key }}MAXMIND_LICENSE_KEY={{ . | toJSON }}{{ end }}{{ end }}
        EOT

        destination = "secrets/maxmind.env"
        env         = true
      }

      resources {
        cpu    = var.cpu
        memory = var.memory
      }
    }
  }
}
