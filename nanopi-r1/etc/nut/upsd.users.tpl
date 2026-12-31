[admin]
    password = {{ op://Kubernetes/homelab-nut-admin/password }}
    actions = SET
    instcmds = ALL
    upsmon primary

[talos]
    password = {{ op://Kubernetes/homelab-nut-talos/password }}
    upsmon secondary
