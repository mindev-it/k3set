# k3set

Installa e mantiene un k3s a nodo singolo pronto per ospitare progetti web,
e gestisce chi può deployare. Il deploy non passa da k3set: chi deploya
riceve un kubeconfig e usa `kubectl apply`.

Niente demoni nostri e niente stato su disco: bash, `curl`, `jq`, `yq`,
`openssl`, il `kubectl` di k3s. Utenti e accessi stanno nel cluster, quello
che vuole l'amministratore sta in `/etc/k3set/k3set.conf`.

Il progetto gemello su podman, per le VM più piccole, è kubeset-lite.

## Installazione

Su Debian o Ubuntu, da root:

```bash
apt-get install -y git         # se manca
git clone https://github.com/mindev-it/k3set.git && cd k3set
sudo CLUSTER=host5 API_DOMAINS=k3s.example.com ACME_EMAIL=admin@example.com ./install.sh
```

I tre valori finiscono in `/etc/k3set/k3set.conf`, che `install.sh` crea al
primo lancio. Passati di nuovo più avanti, sostituiscono quelli nel file.
Lanciato senza `CLUSTER`, `install.sh` si ferma e stampa il comando da
lanciare, con i valori ricavati dal nome della macchina. In alternativa si
compila a mano `/etc/k3set/k3set.conf` e si rilancia `./install.sh`:

```bash
CLUSTER=host5                  # nome corto del server
API_DOMAINS=k3s.example.com    # nomi DNS dell'API server, separati da virgola
ACME_EMAIL=admin@example.com   # facoltativa
```

- `CLUSTER`: minuscole, cifre e trattini. Alla prima installazione diventa il
  node-name di k3s, che poi non cambia più (i volumi `local-path` sono legati
  a lui). Nei kubeconfig è il nome del cluster e il suffisso di context e
  utente (`alice@host5`), così quelli di server diversi si uniscono con
  `KUBECONFIG=a:b` senza sovrascriversi. Cambiarlo dopo cambia solo i
  kubeconfig generati da lì in poi.
- `API_DOMAINS`: finiscono nel certificato dell'API server (porta 6443). Il
  primo è l'indirizzo scritto nei kubeconfig. Vuoto: nei kubeconfig va l'IP
  del nodo. Con più nomi o spazi servono le virgolette:
  `API_DOMAINS="a.example.com, b.example.com"`.
- `ACME_EMAIL`: Let's Encrypt la usa per gli avvisi di scadenza.

La versione di k3s si sceglie solo alla prima installazione, con una
variabile d'ambiente (default: il canale `stable`):

```bash
sudo K3S_VERSION=v1.37.3+k3s1 ./install.sh
sudo K3S_CHANNEL=v1.36 ./install.sh
```

`install.sh` è rilanciabile: dopo una modifica a `k3set.conf`, o per
aggiornare `/usr/bin/k3set`. Se niente è cambiato non riavvia né k3s né
Traefik. Cosa fa:

1. installa i pacchetti che mancano (`curl jq yq openssl sqlite3`);
2. scrive in `/etc/rancher/k3s/config.yaml` (permessi 600) `node-name` (solo
   la prima volta), `tls-san` da `API_DOMAINS` e
   `write-kubeconfig-mode: "0600"`. Le altre chiavi del file non le tocca;
3. installa k3s se manca, altrimenti lo riavvia se `config.yaml` è cambiato.
   Se un nome è uscito da `API_DOMAINS` lo toglie anche dal certificato
   servito (k3s da solo non lo fa) e verifica che il certificato abbia
   esattamente i nomi della configurazione;
4. configura Traefik (sotto);
5. crea il namespace `k3set`, il ruolo `k3set-deployer` e la protezione dei
   namespace di sistema (file in `roles/`, applicati dal repo);
6. se le regole del firewall chiudono tutto (immagini Oracle), apre 80, 443
   e 6443;
7. copia `bin/k3set` in `/usr/bin/k3set`.

L'hostname della macchina k3set non lo legge e non lo scrive: col node-name
fissato si può cambiare liberamente. Su cloud-init e GCE `install.sh`
impedisce che l'hostname venga riscritto dai metadati a ogni avvio.

### Cambiare gli API domains senza disservizio

Un kubeconfig già consegnato contiene il primo nome di `API_DOMAINS` del
momento in cui è stato generato, e smette di funzionare quando quel nome esce
dal certificato. La migrazione si fa in due passi: prima vecchi e nuovi
insieme (si rigenerano e si consegnano i kubeconfig), poi solo i nuovi.

## HTTPS: Traefik e Let's Encrypt

Traefik (installato da k3s) ha un resolver `letsencrypt` con la verifica
HTTP-01: Let's Encrypt chiama `http://<host>/.well-known/...`, quindi il
DNS dell'host deve puntare al server e la porta 80 essere aperta. Niente
DNS-01, niente certificati wildcard.

`letsencrypt` è il resolver di default di tutto il traffico HTTPS: un
Ingress con un `host` ottiene il certificato anche senza annotation.
L'annotation dei manifest esistenti continua a funzionare:

```yaml
traefik.ingress.kubernetes.io/router.tls.certresolver: letsencrypt
```

Finché il certificato non arriva Traefik risponde col suo certificato di
default (`TRAEFIK DEFAULT CERT`): `k3set status` mostra per ogni host quale
certificato viene servito. Gli errori di Let's Encrypt sono nel log:

```bash
kubectl -n kube-system logs deploy/traefik | grep -i acme
```

Inoltre: la porta 80 rimanda a 443, i certificati stanno in un volume
(`acme.json`) e sopravvivono ai riavvii, `readTimeout=0` sull'HTTPS non
interrompe gli upload lunghi, `externalTrafficPolicy: Local` fa arrivare
alle app l'IP vero del client.

## Utenti

Un utente è un ServiceAccount nel namespace `k3set` con un token che non
scade. Può avere accesso a dei namespace, uno per progetto, oppure a tutti
(globale). Il ruolo è uno solo, `k3set-deployer` (`roles/deployer.yaml`):
pod, Deployment, StatefulSet, Service, Ingress, CronJob, Secret, ConfigMap,
PVC, le risorse di Traefik, `kubectl scale`, `kubectl logs`, `exec`,
`port-forward`, gli eventi. Non può toccare nodi, RBAC e risorse di cluster.

```
k3set user add <nome> [<ns>... | --all]
k3set user grant <nome> <ns>... | --all
k3set user revoke <nome> <ns>... | --all
k3set user list [--json]
k3set user kubeconfig <nome> [--json]
k3set user rotate <nome>
k3set user del <nome>
```

- `add` senza namespace crea l'utente senza accessi. L'accesso globale va
  chiesto con `--all`, non è mai un default.
- `grant <ns>` crea il namespace se non c'è. Su un utente globale è un
  errore. `grant --all` rende l'utente globale e toglie gli accessi per
  namespace, che non servono più. Il namespace `k3set` non si concede:
  contiene i token di tutti.
- `revoke <ns>` toglie l'accesso al namespace, `revoke --all` toglie tutti
  gli accessi, globale compreso. Non cancella mai namespace.
- `list`: nome, `globale` o i namespace, data di creazione.
- `kubeconfig` stampa il kubeconfig sullo stdout. Il context ha come
  namespace il primo concesso (nessuno se globale). Con `--json` è su una
  riga sola, da mettere in un secret della CI (vedi
  `examples/github-actions/deploy.yml`).
- `rotate` dà all'utente un token nuovo: quello vecchio smette di
  funzionare (entro una decina di secondi, la cache dell'API server).
- `del` toglie accessi, token e utente.

Esempio:

```bash
sudo k3set user add alice shop blog
sudo k3set user kubeconfig alice > alice.yaml
KUBECONFIG=alice.yaml kubectl -n shop apply -f app.yaml
```

### Cosa può fare chi ha un kubeconfig

- Un utente **globale** va trattato come un amministratore: legge le Secret
  di tutti i namespace, compresi i token degli altri utenti in `k3set`, e
  può creare pod in `kube-system`. Può creare e cancellare namespace, tranne
  `kube-system`, `kube-public`, `kube-node-lease`, `default` e `k3set`
  (`roles/protect-namespaces.yaml`; l'amministratore resta libero).
- Un utente **per namespace** non vede gli altri namespace, ma nel suo può
  tutto, compreso cancellarlo. Può anche creare un pod con un volume
  `hostPath` e da lì arrivare a root sul nodo: non è un isolamento contro
  utenti ostili, è un confine contro gli errori.

## Manutenzione

Tutti i comandi vanno lanciati da root (il kubeconfig di amministratore è
600).

```
k3set status
k3set update [--version=vX.Y.Z+k3sN | --channel=stable|latest|v1.xx] [--yes]
k3set prune
k3set tune status | metrics on|off | gomemlimit <size>|off | zram <size>|off
```

- `status`: k3s, nodo, Traefik, memoria, disco, nomi del certificato API e,
  per ogni host degli Ingress, emittente e scadenza del certificato servito.
- `update`: senza `--yes` dice cosa farebbe e si ferma. Un minor alla volta
  (1.36 → 1.37, non 1.36 → 1.38), mai indietro. Prima fa una copia del
  datastore in `/var/lib/rancher/k3s/server/db/k3set-backup-<versione>.db`
  (si tiene solo l'ultima), poi aggiorna con l'installer ufficiale e
  rigenera la configurazione di Traefik, il cui chart può essere cambiato.
  `config.yaml` e le impostazioni di `tune` restano.
- `prune`: toglie i binari delle versioni precedenti di k3s (circa 250 MB
  l'una) e le immagini dei container che nessun pod usa in quel momento
  (quelle dei CronJob si riscaricano al prossimo giro).
- `tune`, per host da 1-2 GB. Ogni modifica riavvia k3s una volta (i pod non
  si fermano) e sopravvive a riavvii e aggiornamenti:
  - `metrics off`: spegne metrics-server (circa 65 MB). Smettono di
    funzionare `kubectl top` e gli HorizontalPodAutoscaler.
  - `gomemlimit 300M`: limite morbido di memoria per il processo k3s. Vicino
    al limite il garbage collector di Go lavora di più: meno RAM, più CPU.
    k3s non viene mai ucciso per questo.
  - `zram 512M`: swap compresso in RAM. Lo usano k3s e i servizi di sistema,
    non i container delle app (Kubernetes glielo vieta di default).

## Regole per i manifest

- **livenessProbe con `initialDelaySeconds` di almeno 300.** Una probe che
  scatta prima che l'app abbia finito di partire la uccide, l'app riparte e
  viene uccisa di nuovo: centinaia di riavvii che saturano la CPU del server
  intero (è successo, load 21 su 4 CPU). Per app lente a partire, 600. La
  forma comune a k3s e kubeset-lite, per immagini con wget:

  ```yaml
  livenessProbe:
    exec:
      command: [wget, -q, --spider, -T, "4", "http://127.0.0.1:3000/health"]
    initialDelaySeconds: 300
    periodSeconds: 30
    timeoutSeconds: 5
  ```

- `imagePullPolicy: Always`: i tag si riusano (`latest`, `main`).
- Service sempre `ClusterIP`: dall'esterno si entra solo da Traefik.
- `strategy: Recreate` per le app con un database dentro il pod (SQLite,
  DuckDB) o un volume `ReadWriteOnce`: il pod vecchio si ferma prima che
  parta il nuovo.
- Volumi: `storageClassName: local-path`, `ReadWriteOnce`. Stanno sul disco
  del server, in `/var/lib/rancher/k3s/storage`.
- Probe `httpGet` verso framework che controllano l'host (Django
  `ALLOWED_HOSTS` e simili): aggiungere
  `httpHeaders: [{name: Host, value: <dominio>}]`, altrimenti la probe
  arriva con l'IP del pod e viene rifiutata.
- Mai script che scrivono in `/proc/sys/vm/drop_caches`: svuotare la cache
  peggiora le prestazioni, il kernel la gestisce da solo.
- Immagini private: la Secret del registry la crea lo script di deploy nel
  namespace del progetto. Sul server non c'è un registry.

Esempi: `examples/app.yaml` (PVC, Deployment, Service, Ingress, CronJob) e
`examples/github-actions/deploy.yml`.

## File

Sul server:

```
/usr/bin/k3set
/etc/k3set/k3set.conf
/etc/rancher/k3s/config.yaml
/etc/systemd/system/k3s.service.d/k3set-gomemlimit.conf    (tune)
/etc/systemd/system/k3set-zram.service                     (tune)
/etc/sysctl.d/99-k3set-zram.conf                           (tune)
```

Nel cluster, con la label `app.kubernetes.io/managed-by: k3set`: namespace
`k3set`, ClusterRole `k3set-deployer`, ValidatingAdmissionPolicy
`k3set-protect-namespaces`, HelmChartConfig `traefik` in `kube-system`, e
per ogni utente (label `k3set/user: <nome>`) ServiceAccount e Secret del
token in `k3set`, ClusterRoleBinding o RoleBinding `k3set-<nome>`.

## Licenza

GPL-3.0, vedi `LICENSE`.
