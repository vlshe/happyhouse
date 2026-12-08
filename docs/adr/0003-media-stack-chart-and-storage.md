# ADR 0003: Media stack chart and storage layout

- **Status:** Accepted
- **Date:** 2026-06-09

## Context

Migrating the six-app media automation suite (Sonarr, Radarr, Prowlarr, Bazarr, Jellyseerr, qBittorrent; Jellyfin runs separately on the NAS) from Docker Compose to K3s required preserving existing configuration/SQLite state owned by UID `1000` / GID `3002`, routing behind the external TLS edge proxy, and mounting NAS NFS exports (`/appdata`, `/media`, `/Tank`) without SQLite locking failures.

## Decision

### 1. Single suite chart pinned to worker node

Package all six apps in one Helm chart ([`services/apps/jellyarr`](../../services/apps/jellyarr)) deployed to namespace `media`, sharing `global` NFS, UID/GID (`1000:3002`), and `nodeSelector` (`kubernetes.io/hostname: k3s-agent-1`) settings so control-plane resources on `k3s-server-1` remain free.

### 2. Plain HTTP `IngressRoute` behind edge TLS

Expose each app via a Traefik `IngressRoute` on entrypoint `web` (`websecure` is disabled in [`services/infra/traefik/values.yaml`](../../services/infra/traefik/values.yaml)). The edge proxy LXC (`10.0.2.10`) terminates wildcard TLS and forwards HTTP to `10.0.3.22:80`, avoiding duplicate cert-manager setups inside K3s.

### 3. Hybrid `local-path` + NFS storage (`SQLite on NFS` and `subPath` fixes)

Running Sonarr/Radarr/Prowlarr/Bazarr/Jellyseerr SQLite databases directly on NFS caused lock contention and slow queries. The chart splits storage across three tiers:

| Tier | Claim / PV | Backing storage | Purpose |
|---|---|---|---|
| Node SSD | `<app>-config-local-pvc` (`local-path`, `RWO`) | `k3s-agent-1` SSD | Active config root and SQLite `.db` files for the 5 SQLite apps |
| Dynamic NFS | `<app>-config-pvc` (`nfs-appdata-csi`, `RWX`) | `10.0.2.99:/appdata` | Large non-SQLite subdirs (`MediaCover`, `Backups`, `backup`, `cache`) mounted via `subPath`, plus full qBittorrent config |
| Static NFS | `media-pvc`, `downloads-pvc` (`Retain`, `RWX`) | `10.0.2.99:/media` (`library/shows`, `library/movies`), `10.0.2.99:/Tank` (`subPath: downloads`) | Bulk media library and torrent downloads |

An idempotent `migrate-config` init container copies legacy config files (excluding large cover/backup subdirs) from the NFS claim to the `local-path` claim on first boot, sets `1000:3002` ownership, and writes `.migrated`. When NFS root-squash blocks client `chown` on `/appdata` or `/Tank/downloads`, ownership (`1000:3002`) is set directly on the NAS (`/export/appdata`, `/export/Tank/downloads`).

## Consequences

- Eliminates SQLite-over-NFS lock stalls while keeping bulk covers, backups, downloads, and media on NAS storage with `Retain` protection on media/downloads PVs.
- Because `/Tank` and `/media` are separate NFS exports, completed imports copy-and-delete across filesystems rather than hard-linking.
- Pinning `local-path` claims to `k3s-agent-1` ties media-stack availability to that worker node.
