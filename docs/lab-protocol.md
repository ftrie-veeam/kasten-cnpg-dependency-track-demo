# Laborprotokoll lab-cluster: Dependency-Track auf CNPG mit Kasten (2026-12-02)

Veeam Kasten sichert Dependency-Track (DT) inklusive einer CloudNativePG-Datenbank mit Primary und Replica.
Der CNPG-Blueprint aus [kastenhq/blueprint-ai/cnpg-example](https://github.com/kastenhq/blueprint-ai/tree/main/cnpg-example)
pausiert vor dem Snapshot den WAL-Replay auf der Replica. Gesichert wird nur die Replica-PVC; beim Restore
promotet CNPG sie automatisch zum Primary und baut eine neue Replica per Streaming auf.

> **Lab log** of the first manual setup on 2026-12-02 (cluster `lab-cluster`, Kasten 9.0.11), in German.
> The commands and file names show the state at that time. For colleagues, the parameterized version in the
> [README](../README.md) is the relevant one. Old → new:
>
> | at that time | today |
> |---|---|
> | `manifests/00-rwx-test.yaml` | `manifests/rwx-test.yaml` + `scripts/01-rwx-test.sh` |
> | `manifests/01-db-secret.yaml`, KEK by hand | `scripts/10-install.sh` (secrets generated) |
> | `manifests/02-cnpg-cluster.yaml` | `manifests/cnpg-cluster.yaml` |
> | `manifests/03-dt-values.yaml` | `manifests/dt-values.yaml` |
> | `manifests/10-blueprint.yaml`, `11-blueprintbinding.yaml` | `kasten/blueprint.yaml`, `kasten/blueprintbinding.yaml` |
> | `manifests/12-policy.yaml` | `manifests/policy.yaml` |
> | `./backup.sh`, `./restore.sh`, `dt-api.sh` | `scripts/backup.sh`, `scripts/restore.sh`, `scripts/dt-api.sh` |
> | `admin-credentials.txt` | `.secrets/dt-admin-password` |
> | SBOM commands, OSV via curl | `scripts/20-demo-data.sh` |
>
> Hostnames, IPs, node, cluster and profile names are anonymized (`*.example.lan`,
> `192.0.2.0/24` per RFC 5737, `node-1/-2`, `lab-cluster`, `minio-lab`). In your own cluster these values come from `config.env`.

## Umgebung (Stand 2026-12-02)

| Komponente | Version / Wert |
|---|---|
| Cluster | RKE2 `lab-cluster`, 2 Nodes (`node-1`, `node-2`, je 6 CPU / 15 GiB), Kubernetes v1.36.5+rke2r1 |
| Veeam Kasten | 9.0.11 (Chart `k10-9.0.1101`) |
| Storage | Longhorn v1.12.1, StorageClass `longhorn`, VolumeSnapshotClass `longhorn-snapshot-vsc` (Kasten-annotiert) |
| CNPG | Chart `cloudnative-pg` 0.29.1, Operator 1.30.1, Release `cloudnative-pg-operator` in `cloudnative-pg-operator` |
| PostgreSQL | `ghcr.io/cloudnative-pg/postgresql:18-minimal-trixie`, 2 Instanzen |
| Dependency-Track | Chart `dependency-track` 2.0.0, App 5.0.4, Topologie `split` |
| Blueprint-Image | `ghcr.io/kastenhq/blueprint-ai/kasten-tools:9.0.11` (Tag existiert, passt exakt zur Kasten-Version) |
| Ingress | IngressClass `nginx`, Host `dt.lab-cluster.example.lan`, kein TLS |
| Export-Profil | `minio-lab` |

## Installation

### 0. Vorprüfungen

```bash
kubectl config current-context        # lab-cluster
kubectl get nodes
helm ls -n kasten-io                  # k10 9.0.11
kubectl get ingressclass              # nginx
kubectl -n kasten-io get profiles
```

**Longhorn-RWX:** Longhorn meldet auf beiden Nodes `NFSClientInstalled=True` und `RequiredPackages=True`:

```bash
kubectl -n longhorn-system get nodes.longhorn.io -o json \
  | jq -r '.items[] | .metadata.name as $n | .status.conditions[] | "\($n)\t\(.type)\t\(.status)"'
```

Funktionstest mit `manifests/00-rwx-test.yaml`: eine 1Gi-RWX-PVC und zwei Pods, je
einer pro Node (`nodeName`). Beide Pods sehen die Datei des jeweils anderen, der Mount ist NFSv4.1 über den
Longhorn-share-manager. Danach wurden die Testobjekte gelöscht (`kubectl delete -f manifests/00-rwx-test.yaml`).

> Hinweis: Longhorn meldet `Multipathd=False` (bekanntes multipathd-Problem, siehe
> https://longhorn.io/kb/troubleshooting-volume-with-multipath) und `KernelModulesLoaded=False` (nur `dm_crypt`,
> relevant nur für verschlüsselte Volumes). Für die Demo hatte beides keine Auswirkung.

### 1. CNPG-Operator

Auf dem Cluster lagen verwaiste CNPG-CRDs vom 30.11.2026 ohne Operator. Sie gehören laut Helm-Annotation dem
Release `cloudnative-pg-operator` im Namespace `cloudnative-pg-operator`. Mit einem anders benannten Release
(z. B. `cnpg`) bricht `helm install` mit `invalid ownership metadata` ab. Deshalb heißt das Release genauso,
dann übernimmt Helm die CRDs ohne manuellen Eingriff:

```bash
helm repo add cloudnative-pg https://cloudnative-pg.github.io/charts
helm repo update cloudnative-pg
helm install cloudnative-pg-operator cloudnative-pg/cloudnative-pg \
  --namespace cloudnative-pg-operator --create-namespace \
  --version 0.29.1 --wait --timeout 5m
```

### 2. Namespace, Secrets, CNPG-Cluster

```bash
kubectl create namespace dt-demo
kubectl apply -f manifests/01-db-secret.yaml      # Secret dependency-track-db (basic-auth, username/password)
kubectl -n dt-demo create secret generic dependency-track-secret-management \
  --from-literal=kek="$(openssl rand -base64 32)"
kubectl apply -f manifests/02-cnpg-cluster.yaml
kubectl -n dt-demo wait cluster.postgresql.cnpg.io dependency-track-db --for=condition=Ready --timeout=8m
```

Der KEK ist ein normales Secret im Namespace `dt-demo` und wird von Kasten mitgesichert. Ohne ihn lassen sich
die in der DB verschlüsselt gespeicherten DT-Secrets nach einem Restore nicht mehr entschlüsseln. Den KEK nie
neu erzeugen, solange die DB weiterlebt.

Dauer bis `Ready`: 85 s (Primary `dependency-track-db-1` auf `node-1`, Replica `dependency-track-db-2` auf `node-2`).

### 3. Dependency-Track

Values: `manifests/03-dt-values.yaml`

```bash
helm repo add dependency-track https://dependencytrack.github.io/helm-charts
helm install dependency-track dependency-track/dependency-track --version 2.0.0 \
  -n dt-demo -f manifests/03-dt-values.yaml --wait --timeout 15m
```

Dauer: 74 s (inkl. Schema-Migration). Ergebnis: Deployments `dependency-track-api-server-web`,
`dependency-track-api-server-worker`, `dependency-track-frontend`, RWX-PVC `dependency-track-storage` (10Gi),
Ingress `dependency-track` (`/api` → api-server, `/` → frontend).

Prüfen:

```bash
curl -I http://dt.lab-cluster.example.lan/
curl http://dt.lab-cluster.example.lan/api/version
```

> **DNS fehlt (Stand 2026-12-02):** `dt.lab-cluster.example.lan` löst nicht auf. `lab-cluster.example.lan` zeigt auf
> `192.0.2.20`, und der Ingress antwortet dort (ebenso auf den Node-IPs). Benötigt wird ein A-Record
> `dt.lab-cluster.example.lan → 192.0.2.20` (oder Wildcard `*.lab-cluster.example.lan`). Bis dahin:
>
> ```bash
> curl -I --resolve dt.lab-cluster.example.lan:80:192.0.2.20 http://dt.lab-cluster.example.lan/
> curl --resolve dt.lab-cluster.example.lan:80:192.0.2.20 http://dt.lab-cluster.example.lan/api/version
> ```
>
> Ergebnis: `HTTP 200` bzw. `{"application":"Dependency-Track","version":"5.0.4",...}`.

### 4. Blueprint, Binding, Policy

```bash
kubectl apply -f manifests/10-blueprint.yaml          # unverändert aus dem Repo, Image-Tag 9.0.11
kubectl apply -f manifests/11-blueprintbinding.yaml   # bindet an ALLE clusters.postgresql.cnpg.io im Cluster
kubectl apply -f manifests/12-policy.yaml             # dt-demo-backup, @onDemand, Export nach minio-lab
```

Die Policy schließt per `excludeResources` alles mit dem Label `cnpg.io/instanceRole: primary` aus, also
die Primary-PVC (und den Primary-Pod).

> Die BlueprintBinding gilt clusterweit für jeden CNPG-`Cluster` ohne eigene Blueprint-Annotation. Kommen später
> weitere CNPG-Cluster hinzu, laufen deren Backups ebenfalls über diesen Blueprint.

### 5. Demo-Daten (REST-API)

**SBOMs** aus drei älteren öffentlichen Images, damit Schwachstellen auftauchen (syft 1.57.2 per Homebrew):

```bash
syft -q registry:docker.io/library/nginx:1.25.3               -o cyclonedx-json@1.6=sboms/nginx-1.25.3.cdx.json
syft -q registry:docker.io/library/postgres:14.10             -o cyclonedx-json@1.6=sboms/postgres-14.10.cdx.json
syft -q registry:docker.io/library/python:3.9-slim-bullseye   -o cyclonedx-json@1.6=sboms/python-3.9-slim-bullseye.cdx.json
# Datei-Einträge entfernen (sonst ~4000-7600 "components" pro Image), nur Pakete behalten:
for f in sboms/*.cdx.json; do
  jq '.components |= map(select(.type != "file"))' "$f" > "${f%.cdx.json}.pkgs.cdx.json"
done
```

> **CycloneDX 1.7 wird von DT 5.0.4 abgelehnt** (`400 Unrecognized specVersion 1.7`). syft erzeugt standardmäßig
> 1.7, deshalb explizit `cyclonedx-json@1.6` angeben (bzw. per `syft convert ... -o cyclonedx-json@1.6`).

**Admin-Passwort:** Beim ersten Login erzwingt DT einen Passwortwechsel. Per API:

```bash
source ./dt-api.sh
NEWPW=$(cat admin-credentials.txt)
"${CURL[@]}" -X POST "$DT/api/v1/user/forceChangePassword" \
  --data-urlencode username=admin --data-urlencode password=admin \
  --data-urlencode "newPassword=$NEWPW" --data-urlencode "confirmPassword=$NEWPW"
TOKEN=$(dt_token)     # POST /api/v1/user/login
```

**Upload** mit automatischer Projektanlage:

```bash
"${CURL[@]}" -H "Authorization: Bearer $TOKEN" -X POST "$DT/api/v1/bom" -F autoCreate=true \
  --form-string projectName=nginx --form-string projectVersion=1.25.3 \
  -F "bom=@sboms/nginx-1.25.3.pkgs.cdx.json"
# analog postgres 14.10 und python 3.9-slim-bullseye
```

**Schwachstellenquellen:** Ab Werk ist in DT 5 nur NVD aktiv (CPE-Matching). Für Debian-Pakete aus
Container-Images ergab das nur 2/5/2 Findings. Deshalb wurde OSV aktiviert, inkl. Ökosystem `Debian`
(DT 5 konfiguriert Datenquellen über die v2-Extension-API, nicht mehr über `configProperty`):

```bash
"${CURL[@]}" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -X PUT \
  "$DT/api/v2/extension-points/vuln-data-source/extensions/osv/config" \
  -d '{"config":{"dataUrl":"https://storage.googleapis.com/osv-vulnerabilities","enabled":true,
       "ecosystems":["PyPI","NuGet","Maven","Go","npm","Debian"],"aliasSyncEnabled":false,
       "incrementalMirroringEnabled":true}}'
"${CURL[@]}" -H "Authorization: Bearer $TOKEN" -X POST "$DT/api/v2/vuln-data-sources/osv/mirror-runs"
```

> **OSV-Mirror-Dauer:** Mit allen Default-Ökosystemen (npm hat > 200.000 OSV-Einträge) hätte der Mirror über
> eine Stunde gebraucht, bevor er Debian erreicht. Deshalb wurden die Ökosysteme auf `Debian`, `PyPI`, `Go`
> reduziert (genau das, was in den drei SBOMs vorkommt). Ein laufender Mirror lässt sich per API nicht
> abbrechen (`409 mirror-already-running`, kein Cancel-Endpoint). Ein `kubectl rollout restart` des Workers
> hat die Mirror-Aktivität mit der neuen Konfiguration neu gestartet. Ergebnis: 88.653 Einträge in 17:20 min.

Danach Neuanalyse je Projekt (`POST /api/v1/finding/project/<uuid>/analyze`). Demo-Datenstand (Baseline):

| Projekt | Komponenten | Schwachstellen | Critical | High | Medium | Low |
|---|---|---|---|---|---|---|
| nginx 1.25.3 | 151 | 233 | 23 | 82 | 88 | 18 |
| postgres 14.10 | 149 | 431 | 23 | 98 | 95 | 18 |
| python 3.9-slim-bullseye | 116 | 56 | 1 | 18 | 21 | 6 |

## Demo-Ablauf im Kasten-Web-UI (für den Termin)

Dashboard: `https://kasten.lab-cluster.example.lan/k10/` (LDAP-Login). Daneben ein Tab mit
`http://dt.lab-cluster.example.lan` (DT-Login `admin`, Passwort in `admin-credentials.txt`) und ein Terminal für
`kubectl -n dt-demo get pods -L cnpg.io/instanceRole -w`.

1. **Ausgangslage zeigen:** In DT die drei Projekte mit ihren Findings. Im Terminal Primary und Replica.
2. **Backup:** Kasten → *Policies* → `dt-demo-backup` → *Run Once*. Unter *Dashboard → Actions* laufen
   Backup (~35 s) und Export (~2:30 min) durch. Für die Blueprint-Story im Terminal:
   `kubectl logs -n kasten-io -l component=kanister --tail=5000 | grep -oE '"Pod_Out":"[^"]*WAL replay[^"]*"'`
3. **Schaden:** In DT *Projects* → `nginx 1.25.3` → *Delete*.
4. **Restore:** Kasten → *Applications* → `dt-demo` → ⋮ → *Restore* (öffnet die Restore-Point-Liste,
   gefiltert auf `dt-demo`). In der Liste die Zeile mit **Type „Exported“** und Profile `minio-lab`
   wählen, **nicht** „Snapshot“ (Begründung siehe Warnung unten) → ⋮ → *Restore*. Im Dialog:
   - *Namespace*: `dt-demo` ist vorausgewählt (In-Place).
   - **„Don't wait for workloads to be ready“ anhaken.** Ohne diese Option stellt Kasten den
     CNPG-`Cluster`-CR erst nach dem Warten auf die Deployments wieder her, und Web/Worker werden ohne DB
     nie ready. (Entspricht `skipWaitForWorkloadReady: true` in [scripts/restore.sh](../scripts/restore.sh).)
   - Die Hook-Schalter *Before / After* aus lassen: Der CNPG-Blueprint läuft über die BlueprintBinding
     automatisch (restorePrehook/-posthook).
   - *Alternate Location Profile* aus lassen: Kasten nimmt automatisch `minio-lab`.
   - *Overwrite existing*, *Data-Only*, *Volume-Clones*, *Transforms*: aus.
   - *Artifacts*: alles ausgewählt lassen. Enthalten sind 2 PVCs (Replica + File-Storage) und 33 Spec-
     Artefakte, darunter der `Cluster`-CR, aber auch `blueprint`/`blueprintbinding` aus `kasten-io` und die
     Rancher-App `catalog.cattle.io/apps dependency-track`. Unkritisch, die Inhalte sind identisch.
   - *Restore* klicken.

   - Es folgt ein Bestätigungsdialog „Confirm Restore … using the restore point from <Datum/Uhrzeit>“:
     Uhrzeit mit dem gewünschten Export vergleichen, dann *Restore*.

   Die UI erzeugt daraus eine RestoreAction `dt-demo-<suffix>` mit `skipWaitForWorkloadReady: true`, Ziel
   `dt-demo` und dem gewählten Export-RP, also genau das, was [scripts/restore.sh](../scripts/restore.sh) per CLI anlegt.
5. **Ergebnis zeigen:** siehe unten (Durchlauf vom 2026-12-02).

### Generalprobe im UI (2026-12-02, 18:29–18:42)

Backup per *Run Once*, Projekt `nginx 1.25.3` gelöscht, Restore per UI aus dem Export `scheduled-66gp6fmpvw`
mit „Don't wait for workloads to be ready“. Die Zeiten sind ab dem Klick auf *Restore* im Bestätigungsdialog gemessen.

| Zeit | +min | Ereignis |
|---|---|---|
| 18:29:20 | – | *Run Once* (`policy-run-s4klv`) |
| 18:29:57 | – | Backup lokal fertig (37 s), Snapshots `dependency-track-db-1` (Replica) + `dependency-track-storage` |
| 18:33:42 | – | Export fertig (4:22 min) |
| 18:34:42 | 0:00 | Restore bestätigt (`dt-demo-ks5d5`) |
| 18:35:20 | 0:38 | restorePrehook fertig: „CR, pods and PVCs are gone after 30s“ (vorher 3:10 min, jetzt `smartShutdownTimeout: 15`) |
| 18:35:30 | 0:48 | DT nicht erreichbar (503), Kasten baut den Namespace ab |
| 18:36:39 | 1:57 | alte File-Storage-PVC weg |
| 18:38:05 | 3:23 | PVCs `dependency-track-db-1` + `dependency-track-storage` aus MinIO angelegt |
| 18:38:16 | 3:34 | Cluster-CR wiederhergestellt |
| 18:39:44 | 5:02 | `dependency-track-db-1` ist Primary, Join-Job für neue Replica `dependency-track-db-2` |
| 18:40:19 | 5:37 | **DT-API wieder 200, UI erreichbar** |
| 18:41:48 | 7:06 | Cluster `healthy`, `dependency-track-db-2` streamt |
| 18:41:59 | 7:17 | RestoreAction `Complete` (restorePosthook hat auf Ready gewartet) |

Ergebnis: `nginx 1.25.3` wieder da (gleiche UUID, 233 Findings), Primary/Replica getauscht, Streaming aktiv.

> Der UI-Restore dauerte länger als der CLI-Restore aus dem Export (3:46 min). Der Unterschied liegt fast
> komplett vor dem Datenrestore: Beim CLI-Lauf war der Namespace schon leer (abgebrochener Vorlauf). Hier
> musste Kasten erst Deployments und die RWX-File-Storage-PVC abbauen (bis +1:57) und die PVCs danach aus
> MinIO befüllen (bis +3:23). Für die Demo mit **~5:30 min bis DT wieder erreichbar** und **~7:20 min bis
> Complete** planen.

## Demo-Ablauf per CLI (Test und Fallback)

Skripte: [scripts/backup.sh](../scripts/backup.sh) (Policy einmal ausführen, Zeiten, Snapshots, Hook-Log) und
[scripts/restore.sh](../scripts/restore.sh) (In-Place-Restore aus dem neuesten **Export**-Restore-Point mit
`skipWaitForWorkloadReady: true`, Zeiten bis UI erreichbar).

### 1. Backup

```bash
./backup.sh
kubectl logs -n kasten-io -l component=kanister --tail=5000 | grep -oE '"Pod_Out":"[^"]*WAL replay[^"]*"'
kubectl get volumesnapshot -n dt-demo
```

Ergebnis Baseline-Lauf (RunAction `run-dt-demo-2mq8z`):

```
17:19:55 RunAction run-dt-demo-2mq8z
17:20:24 local backup Complete after 30s
17:22:45 RunAction (backup + export) Complete after 171s
k10-csi-snap-nx5md5p4sppdz8bw   true    dependency-track-storage
k10-csi-snap-w46fw5xgjbpfd4xf   true    dependency-track-db-2        <- Replica, KEINE Primary-PVC
"Pod_Out":"Pausing WAL replay on replica dependency-track-db-2"
"Pod_Out":"WAL replay paused: t"
"Pod_Out":"Resuming WAL replay on replica dependency-track-db-2"
"Pod_Out":"WAL replay paused after resume: f"
```

Filter-Prüfung bestanden: pro Lauf genau ein VolumeSnapshot der Replica-PVC plus einer der File-Storage-PVC.

> Kanister schreibt die Resume-Zeilen bis zu 5× ins Log (gleiche ActionSet, gleicher Job, < 50 ms Abstand).
> Das ist nur ein Logging-Effekt, der Hook läuft einmal.

### 2. Projekt löschen

In der UI (Projects → nginx 1.25.3 → Delete) oder per API:

```bash
source ./dt-api.sh; TOKEN=$(dt_token)
"${CURL[@]}" -H "Authorization: Bearer $TOKEN" -X DELETE "$DT/api/v1/project/7497598a-c652-47f5-b641-1238856f9fd3"
```

### 3. In-Place-Restore – **aus dem Export**

```bash
./restore.sh                      # neuester Restore Point mit Label k10.kasten.io/exportProfile
./restore.sh scheduled-gc8r2tmgsw # oder explizit die Baseline
```

Die RestoreAction setzt `skipWaitForWorkloadReady: true` und gibt kein `profile` an (Kasten 9.0.11 liest es aus
der RestorePointContent). Den Cluster-CR löscht der `restorePrehook` des Blueprints (Kasten ≥ 9.0.10), ein
manuelles Löschen ist nicht nötig.

> ⚠️ **Nicht aus dem lokalen Restore Point wiederherstellen.** `longhorn-snapshot-vsc` hat
> `parameters.type: snap`: Der Snapshot liegt *im* Longhorn-Volume (`snap://pvc-…/snapshot-…`). Der
> restorePrehook löscht die CNPG-PVCs, der In-Place-Restore ersetzt außerdem die File-Storage-PVC. Mit
> Reclaim-Policy `Delete` verschwinden die Longhorn-Volumes und mit ihnen die Snapshots. Der erste Testlauf
> (`restore-dt-demo-tdldm`, lokaler RP `scheduled-gc8r2`) blieb deshalb bei 9 % hängen und wurde per
> `CancelAction` abgebrochen. Die lokalen Restore Points `scheduled-6mwsr` und `scheduled-gc8r2` sind seitdem
> **unbrauchbar**.

Ergebnis (`restore-dt-demo-vwb6x` aus `scheduled-gc8r2tmgsw`), Ablauf laut Monitor:

| Zeit | Ereignis |
|---|---|
| 17:33:29 | RestoreAction angelegt (kein CR vorhanden → restorePrehook nicht aufgerufen) |
| 17:34:27 | PVCs `dependency-track-db-2` und `dependency-track-storage` angelegt, Daten aus MinIO |
| 17:34:52 | Cluster-CR wiederhergestellt, CNPG startet `dependency-track-db-2` |
| 17:35:56 | `dependency-track-db-2` ist **Primary**, Join-Job für neue Replica `dependency-track-db-1` |
| 17:36:37 | DT-Deployments ready (UI erreichbar, ~3:08 min nach Start) |
| 17:36:58 | Cluster `healthy`, Replica `dependency-track-db-1` streamt |
| 17:37:14 | RestoreAction `Complete` (restorePosthook wartet auf `Ready`), **3:46 min** |

Prüfungen nach dem Restore:

```bash
kubectl -n dt-demo get clusters.postgresql.cnpg.io dependency-track-db   # healthy, PRIMARY dependency-track-db-2
kubectl -n dt-demo exec dependency-track-db-2 -c postgres -- psql -U postgres -c "select application_name,state from pg_stat_replication;"
#  dependency-track-db-1 | streaming
curl -I http://dt.lab-cluster.example.lan/                                    # HTTP/1.1 200 OK
```

Projekt `nginx 1.25.3` ist wieder da, gleiche UUID, 151 Komponenten, 233 Schwachstellen. Web- und Worker-Pod
starteten 3× neu (Exit 255, kein OOM), weil die DB beim Start noch fehlte. Das ist mit
`skipWaitForWorkloadReady` erwartet.

## Zeiten

| Schritt | Dauer |
|---|---|
| CNPG-Cluster bis Ready (Erstinstallation) | 1:25 min |
| DT-Helm-Install inkl. Migration | 1:14 min |
| OSV-Mirror (Debian/PyPI/Go) | 17:20 min |
| Backup lokal (Snapshots + Hooks) | 30–48 s |
| Backup + Export nach MinIO | 2:30–4:22 min |
| **UI-Restore aus Export (laufende App), bis DT erreichbar** | **5:37 min** |
| **UI-Restore aus Export (laufende App), bis RestoreAction Complete** | **7:17 min** |
| CLI-Restore aus Export in leeren Namespace, bis UI / Complete | ~3:08 / 3:46 min |
| restorePrehook mit `smartShutdownTimeout: 15` | 30 s (mit Default 180: 3:10 min) |

## Was in einer Live-Demo haken kann

1. **Lokaler Restore Point mit Longhorn `type: snap`**, siehe oben. Immer aus dem Export wiederherstellen.
2. **Smart Shutdown verlängert den restorePrehook um ~3 min.** Hat der Cluster beim Restore noch einen CR,
   löscht ihn der Hook. CNPG fährt den Primary per *smart shutdown* herunter und wartet, bis DT seine
   Verbindungen schließt, maximal `smartShutdownTimeout` (Default 180 s). Gemessen: 16:23:16 → 16:26:29 UTC.
   **Behoben** mit `smartShutdownTimeout: 15`: In der UI-Generalprobe brauchte der Hook nur noch 30 s.
3. **Zwei Restore Points pro Lauf** (lokal + Export). In der Kasten-UI den mit „Exported“ / `minio-lab`
   wählen.
4. **DNS-Negativ-Cache auf macOS:** Wenn der Name einmal nicht auflöste, hilft
   `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`.
5. **CycloneDX 1.7** wird von DT 5.0.4 abgelehnt. Neue SBOMs mit `-o cyclonedx-json@1.6` erzeugen.
6. **Kaum Findings ohne OSV:** Bei einer Neuinstallation OSV (Debian/PyPI/Go) aktivieren und den Mirror
   ~20 min vorher laufen lassen. Nach einem Restore ist der Mirror-Stand in der DB mit drin.
7. **BlueprintBinding ist clusterweit:** Jeder weitere CNPG-Cluster auf lab-cluster läuft ebenfalls über den Hook.
8. **Nur 2 Nodes:** Primary und Replica laufen zwingend auf je einem Node. Fällt ein Node während der Demo
   aus, ist die Replica weg und das Backup-Prehook findet keine Replica (der Blueprint überspringt dann
   die WAL-Pause, Snapshot wäre dann der Primary → per Filter ausgeschlossen → **kein DB-Snapshot**).
9. **Kanister-Log-Duplikate** (5× „Resuming…“) nicht als Fehler interpretieren.
10. **`kubectl get backupaction`** ohne vollen Ressourcennamen trifft eine andere API. Immer
    `backupactions.actions.kio.kasten.io` bzw. `restoreactions.actions.kio.kasten.io` verwenden.

## Ressourcen und Limit-Vorschlag

Beobachtet (`kubectl top pods`, inkl. BOM-Upload, Analyse, NVD+OSV-Mirror und nach Restore):

| Pod | Peak Memory | Request jetzt | Limit jetzt |
|---|---|---|---|
| api-server-web | 345 Mi | 256 Mi | 2 Gi |
| api-server-worker | 402 Mi | 256 Mi | 2 Gi |
| frontend | 7 Mi | 32 Mi | 128 Mi |
| DB Primary | 348 Mi | 256 Mi | 1 Gi |
| DB Replica | 190 Mi | 256 Mi | 1 Gi |

Die JVM läuft mit `-XX:MaxRAMPercentage=80.0`, der Heap darf also 80 % des Limits belegen. Vorschlag:

| Pod | Request | Limit | Begründung |
|---|---|---|---|
| api-server-web | 50m / 384Mi | **1Gi** | Heap max ~820 Mi, 2× Peak; Web macht nur API/BOM-Annahme |
| api-server-worker | 50m / 512Mi | **1536Mi** | Analyse und Mirror (NVD + OSV) sind die Lastspitzen; Puffer für größere SBOMs |
| frontend | 10m / 16Mi | **64Mi** | statisches nginx, Peak 7 Mi |
| CNPG | unverändert | 1Gi | passt |

Bei größeren SBOMs (Tausende Komponenten) oder vielen Projekten wieder auf 2 Gi für den Worker gehen.

## Reset vor jedem Termin (Vorschlag)

Ausgangszustand = Baseline-Export-Restore-Point **`scheduled-mnlmxw5jfc`** (2026-12-02 16:41 UTC; 3 Projekte,
Daten wie oben, neue Limits, `smartShutdownTimeout: 15`). Da die Policy `@onDemand` ist, verfällt er nicht
automatisch. In der Kasten-UI: *Applications* → `dt-demo` → Restore Points vom 02.12.2026 17:41 (Exported).

1. Restore auf Baseline: per UI (wie im Demo-Ablauf) oder `./restore.sh scheduled-mnlmxw5jfc`.
2. Prüfen: `kubectl -n dt-demo get clusters.postgresql.cnpg.io` → `healthy`, 3 Projekte in DT.
3. Kein zusätzliches Backup vor dem Termin nötig: Das Backup ist Teil der Demo (Schritt 2).
4. Lokale Restore Points aufräumen (Befehl unten unter „Aufräumen lokaler Restore Points“), damit in der
   Restore-Point-Liste im UI nur Exporte stehen und niemand versehentlich „Snapshot“ wählt.
5. Nach jedem Restore wechseln die Pod-Namen von Primary und Replica (db-1 ↔ db-2). Das ist normal, der
   Blueprint und der Policy-Filter arbeiten mit dem Label `cnpg.io/instanceRole`, nicht mit Namen.

### Umgesetzt am 2026-12-02 (nach dem ersten Restore-Test)

- **Limits:** web 1Gi, worker 1536Mi, frontend 64Mi (`helm upgrade`, Revision 2). Requests unverändert minimal.
- **`spec.smartShutdownTimeout: 15`** im CNPG-Cluster (per `kubectl patch`, ohne Pod-Neustart, und in
  `manifests/02-cnpg-cluster.yaml`). Ist im Baseline-Backup enthalten, das
  verkürzt den restorePrehook von ~3:10 min auf 30 s (gemessen in der UI-Generalprobe).
- Neues Baseline-Backup `run-dt-demo-djs7m`: lokal 36 s, mit Export 2:30 min. Snapshot kam diesmal von
  `dependency-track-db-1` (jetzt Replica), Hook-Log `Pausing/Resuming WAL replay on replica dependency-track-db-1`.

### Aufgeräumt und entschieden am 2026-12-02

- Die lokalen Restore Points `scheduled-6mwsr`, `scheduled-gc8r2`, `scheduled-mnlmx` und `scheduled-66gp6`
  sind gelöscht (Löschen der RestorePointContents, 4 RetireActions `Complete`, 0 VolumeSnapshots übrig).
  Übrig sind nur die vier Exporte.
- `dt-demo` steht in der Kasten-UI als **„Unmanaged“**, weil die Policy nur `@onDemand` läuft. Das ist so gewollt.
- **Keine Retention in der Policy:** Kasten lehnt Retention bei `@onDemand` ab
  (`Retention values not allowed for onDemand frequency`, Policy wird `Failed`). Der Versuch (Snapshot-
  Retention 0, Export `daily: 3`) wurde sofort zurückgerollt, die Policy bleibt `@onDemand` ohne Retention.
  Folgen:
  - Jeder Lauf hinterlässt einen lokalen Restore Point, der nach dem nächsten In-Place-Restore wertlos ist
    → nach jedem Termin aufräumen (siehe Reset).
  - Exporte sammeln sich in MinIO an → ältere Exporte gelegentlich löschen, die Baseline behalten.
  - Alternativ pro Lauf im *Run Once*-Dialog eine „Snapshot Expiration“ setzen.

**Aufräumen lokaler Restore Points** (löscht nur RPCs ohne Export-Label, also die lokalen Snapshots):

```bash
kubectl get restorepointcontents.apps.kio.kasten.io \
  -l 'k10.kasten.io/appNamespace=dt-demo,!k10.kasten.io/exportProfile'          # erst ansehen
kubectl delete restorepointcontents.apps.kio.kasten.io \
  -l 'k10.kasten.io/appNamespace=dt-demo,!k10.kasten.io/exportProfile'
```

### Stand am Ende

- Neueste Baseline ist der Export `scheduled-66gp6fmpvw` (18:29, Generalprobe). `scheduled-mnlmxw5jfc`
  (17:41) ist inhaltlich gleich und kann ebenfalls als Reset-Punkt dienen.
- Offen: Für schnelle *lokale* Restores bräuchte es eine VolumeSnapshotClass mit Longhorn `type: bak`
  (Longhorn-Backup-Target) statt `snap`.
