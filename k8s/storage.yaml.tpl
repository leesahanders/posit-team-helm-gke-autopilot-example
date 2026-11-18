# Rendered by scripts/deploy.sh with envsubst (only ${NAMESPACE} ${NFS_IP} ${FILESTORE_SHARE} are substituted).
#
# Static provisioning against one shared Filestore instance: each product gets its own
# subdirectory, and the PVCs the Helm charts create bind to these PVs by name (volumeName).
# This avoids dynamic provisioning, which on the Basic tier would create a whole new
# Filestore instance (and its multi-TiB minimum bill) for every single PVC.
---
# No-op StorageClass: tells Kubernetes never to dynamically provision for this class.
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: posit-nfs-static
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: Immediate
---
# One-off job that creates the per-product directories on the share and sets ownership.
# Runs as root but NOT privileged — Autopilot allows root UIDs; it's privileged mode it blocks.
# NFS ignores fsGroup, so anything that writes as a non-root UID needs its directory chowned here:
#   uid 999 = Package Manager's rstudio-pm user, and rstudio-server for rootless Workbench.
apiVersion: batch/v1
kind: Job
metadata:
  name: posit-nfs-init
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 2
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: init
          image: busybox:1.36
          command:
            - sh
            - -c
            - |
              set -e
              base=/nfs
              mkdir -p "$base/workbench-home" "$base/workbench-shared" "$base/connect" "$base/pm"
              chmod 0755 "$base/workbench-home" "$base/connect"
              chown 999:999 "$base/workbench-shared" "$base/pm"
              chmod 0775 "$base/workbench-shared" "$base/pm"
              ls -la "$base"
          resources:
            requests: { cpu: 250m, memory: 256Mi }
            limits:   { cpu: 250m, memory: 256Mi }
          volumeMounts:
            - name: nfs-root
              mountPath: /nfs
      volumes:
        - name: nfs-root
          nfs:
            server: ${NFS_IP}
            path: /${FILESTORE_SHARE}
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: posit-workbench-home
spec:
  capacity: { storage: 128Gi }   # all users' home directories share this one volume
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: posit-nfs-static
  mountOptions: [nfsvers=3, hard]
  nfs:
    server: ${NFS_IP}
    path: /${FILESTORE_SHARE}/workbench-home
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: posit-workbench-shared
spec:
  capacity: { storage: 10Gi }
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: posit-nfs-static
  mountOptions: [nfsvers=3, hard]
  nfs:
    server: ${NFS_IP}
    path: /${FILESTORE_SHARE}/workbench-shared
---
# lookupcache=pos is Posit's recommendation for shared Connect / Package Manager data dirs —
# stops stale negative-lookup caching from hiding files another pod just wrote.
apiVersion: v1
kind: PersistentVolume
metadata:
  name: posit-connect
spec:
  capacity: { storage: 100Gi }
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: posit-nfs-static
  mountOptions: [nfsvers=3, hard, lookupcache=pos]
  nfs:
    server: ${NFS_IP}
    path: /${FILESTORE_SHARE}/connect
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: posit-pm
spec:
  capacity: { storage: 100Gi }
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: posit-nfs-static
  mountOptions: [nfsvers=3, hard, lookupcache=pos]
  nfs:
    server: ${NFS_IP}
    path: /${FILESTORE_SHARE}/pm
