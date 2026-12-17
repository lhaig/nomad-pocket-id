# nomad-pocket-id

A Nomad job for a single [Pocket ID](https://pocket-id.org/) instance, deployed with [Ramble](https://ramble.openwander.org/), the Nomad CLI or the [Wander](https://github.com/open-wander/wander) CLI. The job file parses under both Nomad and Wander.

Pocket ID is an OpenID Connect provider that signs users in with passkeys. It is open source under the BSD 2-Clause License.

## Overview

The job runs one task, `pocket-id`, from the `ghcr.io/pocket-id/pocket-id` image. It serves the web interface and the OIDC endpoints on port 1411. The image tag is set by `pocket_id_version`. The default is `v3.2.0`.

Pocket ID stores its data in `/app/data`: SQLite databases by default, and uploaded images. With `postgres_host` set, the database moves to PostgreSQL and `/app/data` keeps only the uploads.

## HTTPS

Passkeys only work over HTTPS, and only on the address in `APP_URL`. Browsers refuse them on plain HTTP except on `localhost`. Set `traefik_host` so that Traefik terminates TLS and the job sets `APP_URL` to `https://<traefik_host>`. Without Traefik, set `app_url` to the HTTPS address of your own proxy.

`APP_URL` must not contain a path. Pocket ID refuses to start with one, and the job rejects one at submit time.

## Prerequisites

1. Nomad clients with the Docker driver and the CNI plugins installed. Bridge networking requires the CNI plugins.

2. Secrets in a [Nomad Variable](https://developer.hashicorp.com/nomad/docs/concepts/variables). The encryption key must be at least 16 bytes:

```bash
nomad var put nomad/jobs/pocket-id \
  encryption_key="$(openssl rand -base64 32)"
```

The job fails to start when `encryption_key` is missing. With an external PostgreSQL database, `postgres_user` and `postgres_password` are required as well. Include all keys in one command, because `nomad var put` replaces the whole variable:

```bash
nomad var put nomad/jobs/pocket-id \
  encryption_key="..." \
  postgres_user="pocket_id" \
  postgres_password="..."
```

Keep the encryption key. Pocket ID cannot read its stored keys and secrets without it.

3. Storage for `/app/data`. The container runs as uid 65532. Choose one approach:

   **Docker bind mount** (default):
   ```bash
   mkdir -p /opt/pocket-id/data
   chown 65532:65532 /opt/pocket-id/data
   ```

   Bind mounts need volumes enabled in the Docker plugin of the Nomad client config:

   ```hcl
   plugin "docker" {
     config {
       volumes {
         enabled = true
       }
     }
   }
   ```

   Warning: a bind mount is a directory on one client. If the allocation is rescheduled to another client, Pocket ID starts with an empty data directory and, with SQLite, loses all users, passkeys and clients. Set `bind_node` to the name of the client that holds the directory to pin the allocation to it. For production, use a host volume or a CSI volume.

   **Nomad host volume**: configure a [host volume](https://developer.hashicorp.com/nomad/docs/configuration/client#host_volume-block) named `pocket-id-data` in the client config. The directory must be owned by uid 65532.

   **CSI volume**: register a CSI volume named `pocket-id-data` before deploying.

## Usage

With Ramble:

```bash
ramble job run lhaig/nomad-pocket-id
```

With the Nomad CLI:

```bash
nomad job run nomad-pocket-id.nomad.hcl
```

### With Traefik

```bash
nomad job run \
  -var="traefik_host=id.example.com" \
  nomad-pocket-id.nomad.hcl
```

When `traefik_host` is set, the job adds Traefik tags, sets `APP_URL` to `https://<traefik_host>` and sets `TRUST_PROXY=true`, so Pocket ID takes the client address from the `X-Forwarded-For` header. `TRUST_PROXY=true` trusts every proxy. If the Pocket ID port can be reached without Traefik, set `trust_proxy` to the addresses of your Traefik instances, for example `-var="trust_proxy=10.0.0.0/8"`.

### First administrator

Open the `APP_URL` address after the first deployment. Pocket ID shows a setup page, and whoever opens it first creates the administrator account. Do this straight after deploying.

### With PostgreSQL

Without `postgres_host`, Pocket ID uses SQLite in `/app/data`. To use PostgreSQL:

```bash
nomad job run \
  -var="postgres_host=db.example.com" \
  -var="postgres_database=pocket_id" \
  -var="postgres_sslmode=require" \
  nomad-pocket-id.nomad.hcl
```

The job builds `DB_CONNECTION_STRING` from these variables and the `postgres_user` and `postgres_password` keys. The user and password are URL-encoded, so any characters are allowed.

### Additional settings

`extra_env` passes further environment variables to Pocket ID, for example the SMTP or LDAP settings from the [environment variable reference](https://pocket-id.org/docs/configuration/environment-variables). Do not put secrets in `extra_env`, because job variables are visible in the job specification.

```bash
nomad job run \
  -var='extra_env={"SMTP_HOST":"smtp.example.com","SMTP_PORT":"587","LOG_JSON":"true"}' \
  nomad-pocket-id.nomad.hcl
```

### Sign-in locations

With a [MaxMind](https://www.maxmind.com/) license key, Pocket ID shows the location of each sign-in. Add `maxmind_license_key` to the Nomad Variable. Without it, sign-ins show no location.

## Variables

| Name | Description | Default |
|------|-------------|---------|
| `datacenters` | List of datacenters to deploy to | `["dc1"]` |
| `pocket_id_version` | Image tag for `ghcr.io/pocket-id/pocket-id` | `v3.2.0` |
| `port` | Host port (0 for dynamic) | `0` |
| `cpu` | CPU in MHz | `200` |
| `memory` | Memory in MB | `256` |
| `app_url` | Public URL without a path, used when `traefik_host` is empty | `http://localhost:1411` |
| `traefik_host` | Hostname for Traefik routing. Empty disables Traefik tags | `""` |
| `traefik_entrypoint` | Traefik entrypoint | `https` |
| `trust_proxy` | `TRUST_PROXY`: `true`, `false` or a list of proxy IPs and CIDR ranges. Empty means `true` with `traefik_host` and `false` without | `""` |
| `volume_type` | `bind`, `host` or `csi` | `bind` |
| `host_data_path` | Host path for data (bind mode) | `/opt/pocket-id/data` |
| `bind_node` | Node name to pin the allocation to (bind mode only) | `""` |
| `volume_source` | Nomad volume name (host and csi modes) | `pocket-id-data` |
| `csi_access_mode` | CSI access mode | `single-node-writer` |
| `csi_attachment_mode` | CSI attachment mode | `file-system` |
| `postgres_host` | PostgreSQL host. Empty uses SQLite | `""` |
| `postgres_port` | PostgreSQL port | `5432` |
| `postgres_database` | PostgreSQL database | `pocket_id` |
| `postgres_sslmode` | PostgreSQL `sslmode` | `disable` |
| `extra_env` | Additional environment variables (no secrets) | `{}` |
| `nomad_var_path` | Nomad Variable path for secrets | `nomad/jobs/pocket-id` |
| `service_provider` | Service discovery provider (`nomad` or `consul`) | `nomad` |

### Nomad Variable keys

| Key | Required | Description |
|-----|----------|-------------|
| `encryption_key` | yes | `ENCRYPTION_KEY`, at least 16 bytes |
| `postgres_user` | with `postgres_host` | Database user |
| `postgres_password` | with `postgres_host` | Database password |
| `maxmind_license_key` | no | `MAXMIND_LICENSE_KEY` for sign-in locations |

## Health and shutdown

The service check calls `GET /healthz` on port 1411. When Pocket ID is told to stop, `/healthz` reports that it is draining. The group sets `shutdown_delay` to 10 seconds so Traefik removes the allocation before Pocket ID stops.

## Upgrading Pocket ID

Pocket ID migrates the database forward on start. For this reason the job sets `auto_revert = false`, and a failed deployment is not rolled back to the previous version.

Before changing `pocket_id_version`, back up `/app/data`, the encryption key and, if `postgres_host` is set, the PostgreSQL database. To go back to an older version, restore the backups.

Version 3 has breaking changes for installations upgraded from version 2. Read the [upgrade guide](https://pocket-id.org/docs/setup/upgrade-to-v3) first.

## Tests

```bash
./tests/validate.sh
```

The script runs `nomad fmt -check`, and `nomad job validate` and `wander job validate` against the default variables and several variants. It then renders each variant with `nomad job run -output` and checks the result with grep. No Nomad agent is required. The script expects the `wander` binary in `PATH` or in `$HOME/go/bin`.

## License

MPL-2.0. This applies to the files in this repository, not to Pocket ID.
