# Kasten demo: Dependency-Track on CloudNativePG with a replica blueprint

Veeam Kasten backs up [Dependency-Track](https://dependencytrack.org/) (DT) including a
[CloudNativePG](https://cloudnative-pg.io/) database with primary and replica. The CNPG blueprint from
[kastenhq/blueprint-ai/cnpg-example](https://github.com/kastenhq/blueprint-ai/tree/main/cnpg-example):

- **Backup:** pauses WAL replay on the **replica** (`pg_wal_replay_pause()`), Kasten snapshots only
  the replica PVC (the primary is excluded via a policy filter), then replay resumes. No impact on the primary.
- **Restore:** the `restorePrehook` deletes the CNPG `Cluster` CR including pods/PVCs. Kasten restores the replica PVC
  and the CR, CNPG **promotes the former replica to primary** and builds a new replica via streaming.
  The `restorePosthook` waits for `Ready`.

The DT file storage is a ReadWriteMany PVC (`fileStorage.provider: local`) and is backed up along with it.

```
┌──────────── namespace dt-demo ─────────────────────────────────┐
│  frontend ──┐                                                  │
│  web ───────┼── RWX PVC dependency-track-storage   [snapshot]  │
│  worker ────┘                                                  │
│      │ jdbc  dependency-track-db-rw                            │
│  CNPG primary  ── streaming ──►  CNPG replica                  │
│  PVC  [excluded]                 PVC  [snapshot, WAL paused]   │
└────────────────────────────────────────────────────────────────┘
          Kasten policy (@onDemand): snapshot + export → location profile
```

## Contents

| Path | Purpose |
|---|---|
| `config.env.example` | All cluster-specific values (context, StorageClass, hostname, profile, versions) |
| `scripts/00-preflight.sh` | Read-only checks: Kasten version + matching `kasten-tools` tag, VolumeSnapshotClass, RWX, IngressClass, DNS, leftover CNPG CRDs |
| `scripts/01-rwx-test.sh` | RWX functional test with two pods on two nodes (cleans up afterwards) |
| `scripts/10-install.sh` | CNPG operator, secrets, CNPG cluster, DT, blueprint, binding, policy (idempotent) |
| `scripts/20-demo-data.sh` | DT admin password, enable OSV, SBOMs with syft, upload, analysis |
| `scripts/backup.sh` / `restore.sh` | Backup and in-place restore via CLI with timing (test and fallback) |
| `scripts/cleanup-local-restorepoints.sh` | Delete local restore points, keep the exports |
| `scripts/dt-api.sh` | Call the DT REST API with admin login |
| `manifests/` | Templates (`${VAR}` from `config.env`) for the CNPG cluster, DT Helm values, policy, RWX test |
| `kasten/` | Blueprint + BlueprintBinding, vendored from blueprint-ai (Apache 2.0, commit `d519229`) |
| `docs/lab-protocol.md` | Log of the first setup in a 2-node lab (German, anonymized): results, times, everything that went wrong |

## Prerequisites

- Kubernetes with **Veeam Kasten ≥ 9.0.10** (tested with 9.0.11). Older versions ignore the
  `restorePrehook`, in which case the CNPG CR must be deleted manually before every restore.
- StorageClass with CSI snapshots and a Kasten-annotated VolumeSnapshotClass
  (`k10.kasten.io/is-snapshot-class: "true"`), plus **ReadWriteMany** for the DT file storage
  (tested: Longhorn 1.12 RWX, needs `nfs-common` on the nodes).
- At least **2 nodes** (primary and replica on separate nodes).
- Ingress controller + DNS entry for the DT hostname (or `DT_INGRESS_IP` in `config.env`).
- A Kasten location profile for the export.
- Locally: `kubectl`, `helm`, `jq`, `curl`, `envsubst` (gettext), `openssl`, for demo data also
  [`syft`](https://github.com/anchore/syft) (`brew install syft`).
- Resources: approx. 1.5 GiB RAM in normal operation (requests are minimal, limits total about 4.6 GiB).

Tested versions: CNPG chart 0.29.1 (operator 1.30.1), PostgreSQL 18 (`18-minimal-trixie`), DT chart 2.0.0
(DT 5.0.4), `kasten-tools:9.0.11`, RKE2 1.36, Longhorn 1.12.1.

## Quickstart

```bash
cp config.env.example config.env      # adjust values
bash scripts/00-preflight.sh          # read-only, fix errors
bash scripts/01-rwx-test.sh           # optional, checks RWX across two nodes
bash scripts/10-install.sh            # ~5 min
bash scripts/20-demo-data.sh          # ~20 min (OSV mirror)
bash scripts/backup.sh                # first backup = baseline for resets
```

Then: DT at `http://<DT_HOSTNAME>`, user `admin`, password in `.secrets/dt-admin-password`.

![Dependency-Track project list after 20-demo-data.sh: nginx, postgres and python with 720 vulnerabilities in total](docs/images/dependency-track-projects.jpg)

## Demo flow in the Kasten UI

Have three things open: the Kasten dashboard, DT in a second tab, and a terminal with
`kubectl -n dt-demo get pods -L cnpg.io/instanceRole -w`.

1. **Starting point:** show the DT projects with their findings, plus primary and replica in the terminal.
2. **Backup:** *Policies* → `dt-demo-backup` → ⋮ → *Run Once* → *Yes, Continue* (leave the expiration empty).
   Backup about 40 s, export 2.5 to 4.5 min. Proof that the blueprint ran:
   ```bash
   kubectl logs -n kasten-io -l component=kanister --tail=5000 | grep -oE '"Pod_Out":"[^"]*WAL replay[^"]*"'
   # "Pausing WAL replay on replica dependency-track-db-2" / "WAL replay paused: t" / "Resuming ..." / "... after resume: f"
   ```
3. **Damage:** in DT, delete a project (e.g. `nginx 1.25.3`).
4. **Restore:** *Applications* → `dt-demo` → ⋮ → *Restore*. In the list, pick the row with **Type
   "Exported"**, not "Snapshot" (see gotchas). ⋮ → *Restore*. In the dialog:
   - Namespace `dt-demo` (preselected, in-place)
   - ✅ **"Don't wait for workloads to be ready"**. Without it the restore hangs: Kasten restores the CNPG CR
     only after the deployments are ready, and they never become ready without a DB.
   - Leave everything else (hooks before/after, alternate profile, overwrite, data-only, transforms) off,
     keep all artifacts selected. The blueprint runs automatically via the BlueprintBinding.
   - *Restore* → check the date/time in the confirmation dialog → *Restore*.

   ![Kasten restore dialog: in-place into dt-demo, "Don't wait for workloads to be ready" checked, restore point list shows only exports](docs/images/kasten-restore-dialog.jpg)

5. **Result:** the former replica becomes primary, a new replica is joined, and the project is back in DT.
   Measured: about **5:40 min until DT is reachable again**, about **7:20 min until the RestoreAction is `Complete`**.

The CLI counterpart: `bash scripts/backup.sh`, `bash scripts/dt-api.sh -X DELETE /api/v1/project/<uuid>`,
`bash scripts/restore.sh`.

## Reset before every session

1. Restore to the baseline: in the UI (as in step 4) or `bash scripts/restore.sh <baseline-restore-point>`.
2. `kubectl -n dt-demo get clusters.postgresql.cnpg.io` → `Cluster in healthy state`, all projects in DT.
3. `bash scripts/cleanup-local-restorepoints.sh` removes local restore points, so that only exports show up in the UI.

After every restore the pod names of primary and replica swap (`-1` ↔ `-2`). That is expected: blueprint
and policy filter work with the label `cnpg.io/instanceRole`, not with names.

## What can go wrong (gotchas)

1. **ALWAYS restore from the export, never from a local snapshot.** The restorePrehook deletes the CNPG
   PVCs, and the in-place restore replaces the remaining PVCs. Deleting a volume also deletes all of its
   snapshots, so the local restore point is worthless at that moment. A restore from it hangs (observed at 9 %).
   Only the exported restore point is independent of the volumes. `00-preflight.sh` reminds you of this.
2. **"Don't wait for workloads to be ready"** must be checked in the UI (see above).
3. **Retention:** Kasten does not allow retention with `@onDemand` ("Retention values not allowed for onDemand
   frequency", policy becomes `Failed`). Local RPs and exports pile up → cleanup script, delete old
   exports now and then. The app shows as "Unmanaged" in the UI. That is expected with on-demand.
4. **Leftover CNPG CRDs** from an earlier install make `helm install` abort with *invalid ownership
   metadata*. `00-preflight.sh` shows which `CNPG_OPERATOR_RELEASE`/`_NAMESPACE` matches.
5. **Smart shutdown:** without `smartShutdownTimeout: 15` (already in the template), the restorePrehook waits
   about 3 min for DT to close its DB connections.
6. **CycloneDX 1.7** is rejected by DT 5.0.4 (`Unrecognized specVersion 1.7`). syft must use `@1.6`.
7. **Hardly any findings without OSV:** by default only NVD (CPE matching) is active. OSV with npm would
   take > 1 h to mirror, so the script uses only Debian/PyPI/Go. A running mirror cannot be cancelled via the
   API. If needed, `kubectl rollout restart` the worker.
8. **BlueprintBinding is cluster-wide:** every CNPG cluster without its own blueprint annotation runs through this blueprint.
9. **No replica = no DB snapshot:** if the replica is missing during the backup (e.g. node outage), the hook skips the
   WAL pause and the primary PVC is excluded by the filter, so the backup has no DB volume.
10. **Kanister logs** the resume line several times. It is still only one hook run.
11. Always use full resource names with `kubectl` (`backupactions.actions.kio.kasten.io`). Short names like
    `backupaction` may hit other APIs.

## Credentials

- **DB:** secret `dependency-track-db` (basic-auth). With `DB_PASSWORD` empty, the install script generates a random
  password (`.secrets/db-password`). Keep it stable afterwards: the DB user was created with it.
- **KEK:** secret `dependency-track-secret-management`, created once by the install script. It is backed up along with
  the namespace. Never re-create it while the DB lives on.
- **DT admin:** `.secrets/dt-admin-password`, set by `20-demo-data.sh` on the first login.
- `.secrets/`, `config.env` and `sboms/` are in `.gitignore`.

## Credits

The blueprint and binding in `kasten/` come from
[kastenhq/blueprint-ai](https://github.com/kastenhq/blueprint-ai) (Apache License 2.0). The only change is
the image tag placeholder.
