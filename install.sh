#!/bin/bash
# k3set: installazione su Debian/Ubuntu.
# Da root, idempotente: si rilancia per aggiornare il comando o dopo aver
# cambiato /etc/k3set/k3set.conf.
#
#   sudo ./install.sh
#
# La prima volta, con i valori di /etc/k3set/k3set.conf (vengono salvati lì;
# passati di nuovo più avanti, sostituiscono quelli nel file):
#   sudo CLUSTER=host5 API_DOMAINS=k3s.example.com ACME_EMAIL=a@example.com ./install.sh
#
# Solo alla prima installazione, per scegliere la versione di k3s:
#   sudo K3S_VERSION=v1.xx.y+k3sN ./install.sh
#   sudo K3S_CHANNEL=stable|latest|v1.xx ./install.sh     (default stable)

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# Valori passati per k3set.conf: bin/k3set li azzera quando viene caricato.
ARG_CLUSTER=${CLUSTER:-}
ARG_API_DOMAINS=${API_DOMAINS:-}
ARG_ACME_EMAIL=${ACME_EMAIL:-}

SRC_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=bin/k3set
. "$SRC_DIR/bin/k3set"

[ "$EUID" -eq 0 ] || die "serve root: sudo ./install.sh"
[ -f /etc/debian_version ] || die "supportati solo Debian e Ubuntu"

# 1. Configurazione: creata solo se manca, poi è dell'amministratore.
install -d -m 755 "$(dirname "$CONF")"
if [ ! -f "$CONF" ]; then
    log "creo $CONF"
    cat > "$CONF" <<'EOF'
# Letto da install.sh e da k3set. Dopo una modifica: sudo ./install.sh

# Nome corto del server, minuscole, cifre e trattini (es. host5).
# All'installazione diventa il node-name di k3s, che poi non cambia più
# (i volumi local-path sono legati a lui). Nei kubeconfig è il nome del
# cluster e il suffisso di context e utente: alice@host5.
CLUSTER=

# Nomi DNS dell'API server, separati da virgola. Il primo va nei kubeconfig.
# Vuoto: nei kubeconfig va l'IP del nodo.
API_DOMAINS=

# Email per Let's Encrypt (facoltativa).
ACME_EMAIL=
EOF
fi

# I valori passati sulla riga di comando vanno nel file.
set_conf() {
    local key=$1 val=$2
    [ -n "$val" ] || return 0
    [[ "$val" =~ ^[A-Za-z0-9@._+,\ -]+$ ]] || die "$key: carattere non ammesso in '$val'"
    if grep -q "^$key=" "$CONF"; then
        sed -i "s|^$key=.*|$key=\"$val\"|" "$CONF"
    else
        echo "$key=\"$val\"" >> "$CONF"
    fi
    log "$key=$val salvato in $CONF"
}
set_conf CLUSTER "$ARG_CLUSTER"
set_conf API_DOMAINS "$ARG_API_DOMAINS"
set_conf ACME_EMAIL "$ARG_ACME_EMAIL"

if [ -z "$(. "$CONF"; echo "${CLUSTER:-}")" ]; then
    fqdn=$(hostname -f 2>/dev/null || hostname)
    short=${fqdn%%.*}
    [[ "$short" =~ $NAME_RE ]] || short=host1
    [[ "$fqdn" == *.* ]] || fqdn=k3s.example.com
    cat >&2 <<EOF

k3set: prima di installare servono il nome del server e i suoi domini.
Rilancia passandoli (questi sono ricavati dal nome della macchina, correggili
se serve):

  CLUSTER=$short API_DOMAINS=$fqdn ACME_EMAIL=tu@example.com $0

  CLUSTER      nome corto del server, minuscole, cifre e trattini. Diventa
               il nome del nodo e non cambia più.
  API_DOMAINS  nomi DNS che puntano a questo server, separati da virgola.
               Il primo va nei kubeconfig. Vuoto: si usa l'IP.
  ACME_EMAIL   email per gli avvisi di Let's Encrypt (facoltativa).

Oppure scrivili in $CONF e rilancia $0.
EOF
    exit 1
fi
load_conf

# 2. Pacchetti. yq è quello Python di Debian (sintassi jq).
missing=""
for p in curl jq yq openssl sqlite3; do
    command -v "$p" >/dev/null || missing="$missing $p"
done
if [ -n "$missing" ]; then
    log "installo:$missing"
    apt-get update -qq
    # shellcheck disable=SC2086
    apt-get install -y -qq $missing >/dev/null
fi

# 3. config.yaml di k3s: solo le chiavi di k3set, le altre restano.
before=$(k3s_conf_json)
pinned=$(k3s_conf_get node-name)
if [ -z "$pinned" ]; then
    k3s_conf_edit --arg n "$CLUSTER" '.["node-name"] = $n'
    log "node-name: $CLUSTER"
elif [ "$pinned" != "$CLUSTER" ]; then
    log "il node-name resta $pinned (CLUSTER=$CLUSTER vale per i kubeconfig nuovi)"
fi
k3s_conf_edit --argjson san "$(api_domains | jq -R . | jq -s .)" \
    'if $san == [] then del(.["tls-san"]) else .["tls-san"] = $san end | .["write-kubeconfig-mode"] = "0600"'
after=$(k3s_conf_json)

# 4. L'identità del nodo sopravvive al riavvio: cloud-init e l'agent di GCE
#    non devono riscrivere l'hostname (k3set non lo tocca, ma il node-name è
#    fissato e un hostname che cambia da solo confonde).
if [ -d /etc/cloud/cloud.cfg.d ]; then
    echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
fi
if [ -f /etc/default/instance_configs.cfg ] || command -v google_metadata_script_runner >/dev/null; then
    printf '[Instance]\nset_hostname = false\n' > /etc/default/instance_configs.cfg.template
fi

# 5. k3s.
if ! command -v k3s >/dev/null; then
    if [ -n "${K3S_VERSION:-}" ]; then
        log "installo k3s $K3S_VERSION"
        install_env=(INSTALL_K3S_VERSION="$K3S_VERSION")
    else
        log "installo k3s dal canale ${K3S_CHANNEL:-stable}"
        install_env=(INSTALL_K3S_CHANNEL="${K3S_CHANNEL:-stable}")
    fi
    # Le variabili K3S_* dell'ambiente l'installer le copierebbe nella unit.
    curl -sfL https://get.k3s.io | env -u K3S_VERSION -u K3S_CHANNEL "${install_env[@]}" sh -
    wait_ready
else
    systemctl is-active --quiet k3s || { log "avvio k3s"; systemctl start k3s; }
    wait_ready
    if [ "$before" != "$after" ]; then
        log "$K3S_CONFIG cambiato"
        restart_k3s
    fi
    # Il certificato dell'API server è in cache (Secret k3s-serving e
    # dynamic-cert.json): al riavvio k3s aggiunge i nomi nuovi di tls-san ma
    # non toglie quelli usciti. Cancellare la Secret non basta, k3s la ricrea
    # subito dal certificato che ha in memoria: si tolgono dalla Secret le
    # annotation dei nomi vecchi e un altro riavvio lo rigenera senza. Va
    # fatto con k3s già avviato col tls-san nuovo, altrimenti le rimette.
    want=$(api_domains | sort -u)
    stale=$(comm -13 <(echo "$want") <(api_cert_san_names | sort -u) | grep -v '^$' || true)
    if [ -n "$stale" ]; then
        log "tolgo dal certificato API: $(paste -sd' ' <<< "$stale")"
        kubectl -n kube-system get secret k3s-serving -o json \
            | jq --argjson stale "$(jq -R . <<< "$stale" | jq -s .)" '
                del(.metadata.resourceVersion)
                | .metadata.annotations |= with_entries(select(
                    (.key | startswith("listener.cattle.io/cn-") | not) or (.value as $v | $stale | index($v) | not)))' \
            | kubectl replace -f - >/dev/null
        rm -f /var/lib/rancher/k3s/server/tls/dynamic-cert.json
        restart_k3s
    fi
    # Dopo il riavvio il certificato nuovo arriva con qualche secondo di ritardo.
    for _ in $(seq 1 30); do
        have=$(api_cert_san_names | sort -u)
        [ "$want" = "$have" ] && break
        sleep 2
    done
    [ "$want" = "$have" ] || die "il certificato API ha [$(paste -sd' ' <<< "$have")], dovrebbe avere [$(paste -sd' ' <<< "$want")]: journalctl -u k3s"
fi
log "k3s $(k3s_version), nodo $(kubectl get nodes -o jsonpath='{.items[0].metadata.name}') pronto"

# 6. Traefik.
traefik_apply

# 7. Namespace k3set, ruolo e protezione dei namespace di sistema.
jq -n --arg ns "$NS" '{apiVersion: "v1", kind: "Namespace",
    metadata: {name: $ns, labels: {"app.kubernetes.io/managed-by": "k3set"}}}' \
    | kubectl apply -f - | sed 's/^/k3set: /' >&2
kubectl apply -f "$SRC_DIR/roles/" | sed 's/^/k3set: /' >&2

# 8. Firewall: le immagini Oracle chiudono tutto con un REJECT in INPUT.
if grep -q -- '-j REJECT' <<< "$(iptables -S INPUT 2>/dev/null)"; then
    for port in 80 443 6443; do
        if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
            log "apro la porta $port"
            iptables -I INPUT 1 -p tcp --dport "$port" -j ACCEPT
        fi
    done
    if [ -d /etc/iptables ]; then
        iptables-save > /etc/iptables/rules.v4
    else
        log "ATTENZIONE: /etc/iptables non esiste, le porte si richiudono al riavvio"
    fi
fi

# 9. Il comando si sovrascrive sempre.
install -m 755 "$SRC_DIR/bin/k3set" /usr/bin/k3set

# 10.
log "fatto. Primo utente: k3set user add <nome> <namespace>"
