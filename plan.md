# k3set: piano di sviluppo

Riferimenti:

- `~/Work/Sys/k3s-web-orchestrator` (KWO): il progetto legacy da cui si
  prende quasi tutto. Il `CLAUDE.md` descrive l'architettura; il codice da
  riusare è indicato sezione per sezione qui sotto.
- `~/Work/mindev/kubeset-lite`: il progetto gemello su podman. Da lì si
  prende lo stile: `install.sh` idempotente da root, un solo comando in
  `/usr/bin`, sottocomandi non interattivi, messaggi e documentazione in
  italiano, `log`/`die` sullo stderr con prefisso del comando.

Nome: progetto, comando, namespace, prefissi e percorsi sono tutti `k3set`.
La linea di progetti è k3set (k3s) e kubeset-lite (podman).

## Principio

k3set installa e mantiene un k3s a nodo singolo pronto per ospitare progetti
web, e gestisce chi può deployare. Il deploy non passa da k3set: chi deploya
riceve un kubeconfig e usa `kubectl apply`, come in KWO. Se k3s/Kubernetes fa
già una cosa, k3set non la avvolge.

Bash, `curl`, `jq`, `yq`, `openssl`, `kubectl` (quello di k3s). Nessun demone
nostro, nessuno stato su disco fuori da k3s e dal file di configurazione.

## Cosa si tiene di KWO e cosa no

Si tiene:

- installazione di k3s con scelta della versione (`prompt_k3s_version`,
  `install_k3s` in `install.sh` di KWO, ma senza prompt: vedi sotto);
- node-name e tls-san fissati in `/etc/rancher/k3s/config.yaml`,
  `preserve_hostname` per cloud-init e GCE (`pin_node_identity` in
  `bin/lib/common.sh`);
- Traefik con Let's Encrypt HTTP-01, redirect 80→443 dipendente dalla
  versione del chart (`traefik_chart_major`, `traefik_ports_values` in
  `bin/lib/common.sh`), `acme.json` persistente, `readTimeout=0` su
  websecure, `externalTrafficPolicy: Local` (`generate_traefik_config` in
  `install.sh`);
- il ruolo deployer (`src/roles/deployer.yaml`), con i ritocchi sotto;
- utenti come ServiceAccount con token di lunga durata, scope globale o per
  namespace, kubeconfig anche in forma JSON compatta per la CI
  (`bin/create-user.sh`, `bin/delete-user.sh`, `bin/list-users.sh`);
- aggiornamento di k3s (`bin/update-k3s.sh`), pulizia (`bin/cleanup-k3s.sh`),
  tuning per host piccoli (`bin/tune.sh`), diagnostica (`bin/status.sh`,
  `bin/check-tls.sh`);
- cambio degli API domain con rimozione delle SAN vecchie
  (`bin/rename-host.sh`, parte API);
- le regole sui manifest del `CLAUDE.md` di KWO (probe con
  `initialDelaySeconds` minimo 300, `imagePullPolicy: Always`, Service
  ClusterIP, `Recreate` con DB embedded, `local-path` RWO, header `Host`
  nelle probe dei framework web, mai `drop_caches`): vanno nel README.

Non c'è:

- registry privato (`registry.sh`, `registry-helpers.sh`, `registries.yaml`):
  le immagini arrivano da registry esterni, con l'imagePullSecret creata nel
  namespace dallo script di deploy del progetto;
- DNS-01 e provider DNS (`dns.sh`, `dns-helpers.sh`): solo HTTP-01;
- tenant del legacy (`create-tenant.sh` e compagni, SA e Role dentro il
  namespace): un progetto è un namespace più un grant a un utente;
- cambio dell'hostname della macchina: k3set non lo tocca mai;
- `/var/lib/kwo` (metadata JSON, kubeconfig salvati, archivi) e
  `/var/log/kwo`: lo stato sta nel cluster;
- `kwo-logs`: si usa `kubectl logs` / `journalctl -u k3s`.

I server KWO esistenti restano come sono: k3set è solo per server nuovi e
`install.sh` non deve prevedere migrazioni da KWO.

## Configurazione: `/etc/k3set/k3set.conf`

È l'unica fonte di quello che l'amministratore vuole. Si cambia il file e si
rilancia `install.sh`, come in kubeset-lite.

```bash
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
```

`install.sh` crea il file se manca e, se `CLUSTER` è vuoto o non valido, si
ferma chiedendo di compilarlo e rilanciare. Niente default presi
dall'hostname: sulla VM di prova l'hostname è `localhost`.

## Identità dell'host

- **node-name**: alla prima installazione = `CLUSTER`, scritto in
  `config.yaml`. Ai rilanci non si tocca mai. Se `CLUSTER` è stato cambiato
  dopo, `install.sh` lo dice in una riga (informativa, non è un errore).
- **hostname della macchina**: k3set non lo legge e non lo scrive. Col
  node-name fissato si può cambiare liberamente.
- **cluster name nei kubeconfig**: `CLUSTER` letto al momento della
  generazione. Cluster `host5`, context `alice@host5`, utente `alice@host5`:
  i kubeconfig di server diversi si uniscono con `KUBECONFIG=a:b` senza
  sovrascriversi (in KWO erano tutti `k3s-web-orchestrator`).
- **API domains**: `tls-san` in `config.yaml`, riscritto da `install.sh` a
  ogni lancio da `API_DOMAINS`. Se cambia, restart di k3s. Se un nome è
  stato tolto, va tolto anche dal certificato servito: vedi come lo fa
  `rename-host.sh` (`api_cert_stale_names` e dintorni) e verificarlo sulla
  VM. La migrazione senza disservizio resta in due passi: prima vecchi e
  nuovi insieme, poi solo i nuovi.

## `install.sh` (da root, idempotente, rilanciabile)

Solo Debian e Ubuntu, come kubeset-lite. Nessun prompt: tutto da
`k3set.conf` e da variabili d'ambiente per la versione di k3s
(`K3S_VERSION=v1.xx.y+k3sN` o `K3S_CHANNEL=stable|latest|v1.xx`, default
`stable`), usate solo alla prima installazione.

1. Root, Debian/Ubuntu, `k3set.conf` presente e valido.
2. apt: `curl jq yq openssl`. Attenzione: `yq` di Debian è quello Python
   (kislyuk), sintassi jq, lo stesso usato da kubeset-lite.
3. `config.yaml` di k3s, gestendo solo le chiavi di k3set e lasciando le
   altre (in particolare `disable`, che appartiene a `k3set tune`):
   - `node-name` (solo se manca);
   - `tls-san` da `API_DOMAINS`;
   - `write-kubeconfig-mode: "0600"`. KWO passava 644 come argomento della
     unit systemd: il kubeconfig di amministratore era leggibile da tutti, e
     gli argomenti della unit si perdono a ogni aggiornamento.
4. `preserve_hostname` per cloud-init / GCE come `pin_node_identity`.
5. k3s: installazione se manca (`get.k3s.io` senza argomenti, tutto sta in
   `config.yaml`); se c'è e `config.yaml` è cambiato, restart. Attesa del
   nodo `Ready`.
6. Traefik: `HelmChartConfig` in `kube-system` (sotto). Attesa del rollout.
7. Namespace `k3set`, ClusterRole `k3set-deployer`, policy di protezione
   (sotto).
8. Firewall: se in INPUT c'è un REJECT (immagini Oracle), aprire 80, 443 e
   6443, come fa kubeset-lite per 80/443.
9. `/usr/bin/k3set` sovrascritto sempre.
10. Ultima riga: il comando per creare il primo utente.

## Traefik

Come `generate_traefik_config` di KWO, senza i resolver DNS:

- un solo resolver `letsencrypt`, HTTP-01 su entrypoint `web`, storage
  `/data/acme.json`, email se c'è;
- persistence abilitata, `readTimeout=0` su websecure,
  `externalTrafficPolicy: Local`, redirect 80→443 con
  `traefik_ports_values`;
- novità: resolver di default sull'entrypoint websecure
  (`ports.websecure.tls.certResolver: letsencrypt` nei values del chart, da
  verificare sulla versione del chart in uso), così un Ingress con un host
  ottiene il certificato anche senza annotation. L'annotation
  `traefik.ingress.kubernetes.io/router.tls.certresolver: letsencrypt` dei
  manifest esistenti deve continuare a funzionare: il nome del resolver non
  cambia.

## Ruolo `k3set-deployer`

`roles/deployer.yaml`, preso da `src/roles/deployer.yaml` di KWO con:

- `deployments/scale`, `statefulsets/scale`, `replicasets/scale`: le
  sottorisorse non sono coperte dalla risorsa madre, e `kubectl scale` passa
  da lì;
- `events` in lettura (`get`, `list`, `watch`), per `kubectl describe` e
  `kubectl events`;
- label `app.kubernetes.io/managed-by: k3set`.

Un solo ruolo. Non si prevede un meccanismo per averne altri.

Protezione dei namespace: una `ValidatingAdmissionPolicy` con il suo
binding (`roles/protect-namespaces.yaml`) che nega la DELETE dei namespace
`kube-system`, `kube-public`, `kube-node-lease`, `default`, `k3set`, solo per
le richieste dei ServiceAccount di k3set (`matchConditions` su
`request.userInfo.username` che comincia con `system:serviceaccount:k3set:`).
L'amministratore resta libero. RBAC da solo non sa escludere dei nomi, per
questo serve la policy.

## Utenti

Un utente è un ServiceAccount `<nome>` nel namespace `k3set`, con un token di
lunga durata in una Secret `<nome>-token-<suffisso casuale>` di tipo
`kubernetes.io/service-account-token` (il suffisso serve a `rotate`, vedi
"Stato"). Accesso:

- globale: ClusterRoleBinding `k3set-<nome>` a `k3set-deployer`;
- per namespace: RoleBinding `k3set-<nome>` a `k3set-deployer` in ciascun
  namespace.

Tutto con le label `app.kubernetes.io/managed-by: k3set` e
`k3set/user: <nome>`. Liste e kubeconfig si ricavano dal cluster con queste
label; niente file.

```
k3set user add <nome> [<ns>... | --all]
k3set user grant <nome> <ns>... | --all
k3set user revoke <nome> <ns>... | --all
k3set user list [--json]
k3set user kubeconfig <nome> [--json]
k3set user rotate <nome>
k3set user del <nome>
```

- `add` senza namespace crea l'utente senza accessi e lo dice: il globale va
  chiesto esplicitamente con `--all`, non è un default.
- `grant <ns>` crea il namespace se manca (con la label managed-by). Su un
  utente globale è un errore. `grant --all` crea il ClusterRoleBinding e
  toglie i RoleBinding.
- `revoke` toglie RoleBinding o ClusterRoleBinding. Non cancella mai
  namespace.
- `list`: nome, `globale` oppure i namespace, data di creazione.
- `kubeconfig` stampa sullo stdout: server `https://<primo API domain>:6443`
  (IP del nodo se `API_DOMAINS` è vuoto), CA del cluster, token, nomi come
  in "Identità dell'host", namespace del context = il primo concesso (nessuno
  se globale). `--json` per la variabile `KUBECONFIG` della CI, come KWO.
- `rotate` crea una Secret del token nuova (nome nuovo) e cancella la
  vecchia: il kubeconfig vecchio smette di funzionare.
- `del` toglie binding, Secret e ServiceAccount.

Nomi utente: stessa regex dei nomi DNS di KWO
(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`).

Da scrivere nel README: un utente globale può leggere le Secret di tutti i
namespace, comprese quelle dei token in `k3set`, e creare pod in
`kube-system`. Va trattato come un amministratore.

## Altri comandi

Tutti da root (il kubeconfig di amministratore è 600).

```
k3set update [--version=vX.Y.Z+k3sN | --channel=stable|latest|v1.xx] [--yes]
k3set prune
k3set tune status | metrics on|off | gomemlimit <size>|off | zram <size>|off
k3set status
```

- `update`: da `update-k3s.sh`. Deve preservare `config.yaml` e le drop-in di
  `tune`.
- `prune`: da `cleanup-k3s.sh`.
- `tune`: da `tune.sh`, con i nomi rifatti: drop-in
  `/etc/systemd/system/k3s.service.d/k3set-gomemlimit.conf`,
  `k3set-zram.service`, `/etc/sysctl.d/99-k3set-zram.conf`.
- `status`: da `status.sh` e `check-tls.sh`. k3s attivo e versione, nodo,
  Traefik, memoria, SAN del certificato API, e per ogni host degli Ingress
  l'emittente e la scadenza del certificato servito (SNI su 127.0.0.1:443),
  così si vede chi è ancora sul certificato di default di Traefik.

## Layout

Repo:

```
install.sh
bin/k3set                     unico script, sottocomandi
roles/deployer.yaml           ClusterRole k3set-deployer
roles/protect-namespaces.yaml ValidatingAdmissionPolicy + binding
examples/app.yaml             Deployment + Service + Ingress + CronJob + PVC
examples/github-actions/deploy.yml
README.md  plan.md  AGENTS.md  LICENSE (GPL-3.0, copiare da KWO)
```

`examples/app.yaml` riparte da quello di KWO, con le probe nella forma
comune a kubeset-lite (`livenessProbe` exec con wget, `initialDelaySeconds`
300) e senza riferimenti al registry privato.

`install.sh` applica i file di `roles/` dal repo, non li copia sul server.

Server:

```
/usr/bin/k3set
/etc/k3set/k3set.conf
/etc/rancher/k3s/config.yaml
```

## Ambiente di prova

`root@k3s-local.chdev.eu` (192.168.122.239, rete privata libvirt sulla
macchina di sviluppo). Debian 13, 2 CPU, 2 GB di RAM, niente swap. Pulita:
niente k3s, podman o Caddy. L'hostname è `localhost`. Il repo è già lì in
`/srv/Work/mindev/k3set` via virtiofs: si lancia `install.sh` da quella
cartella, niente copie. Accesso ssh con `~/.ssh/id_ed25519`.

Sulla macchina di sviluppo c'è `kubectl` in `~/.local/bin`: i kubeconfig
generati si provano da lì, contro `https://k3s-local.chdev.eu:6443`.

C'è una snapshot della VM ad oggi: se serve ripartire da zero, chiederlo
all'utente, non tentare di ripristinarla.

La VM non è raggiungibile da internet, quindi Let's Encrypt non può
validare. Si verifica che:

- Traefik provi a ottenere il certificato per l'host dell'Ingress (nei log
  il tentativo e l'errore di validazione);
- l'app risponda in HTTPS col certificato di default:
  `curl -k --resolve app.test:443:192.168.122.239 https://app.test/`;
- la porta 80 rediriga a 443.

Altri server: nessuno. host2, host4 e le A1 non si toccano.

## Fasi

Ogni fase si chiude con le prove sulla VM descritte, l'aggiornamento di
README e di "Stato" qui sotto, e un commit.

0. `git init`, `LICENSE`, `AGENTS.md` (rimanda a `plan.md` e `README.md`, le
   regole di sviluppo sotto), scheletro di `bin/k3set` con `log`, `die`,
   dispatch dei sottocomandi e `--help`.
1. `install.sh` fino a k3s + Traefik + ruolo + policy. Prove: prima
   installazione con `CLUSTER=k3s-local` e `API_DOMAINS=k3s-local.chdev.eu`;
   rilancio senza modifiche (niente restart di k3s); node-name `k3s-local`
   con hostname `localhost`; `config.yaml` in 600 e chiavi corrette;
   redirect 80→443; tentativo ACME nei log.
2. `k3set user`. Prove dalla macchina di sviluppo: utente con un namespace
   applica `examples/app.yaml` nel suo namespace e non vede gli altri;
   utente globale crea un namespace e non riesce a cancellare `kube-system`;
   `kubectl scale` e `kubectl describe` con gli eventi; `rotate` invalida il
   kubeconfig vecchio; due kubeconfig uniti con `KUBECONFIG=a:b` senza
   collisioni; `del` non lascia oggetti con la label `k3set/user`.
3. API domains: aggiunta di un secondo nome in `API_DOMAINS` (es. un nome in
   `/etc/hosts`), rilancio, il certificato API lo contiene; tolto, rilancio,
   il certificato non lo contiene più. Cambio di `CLUSTER`: i kubeconfig
   nuovi usano il nome nuovo, il node-name resta.
4. `status`, `prune`, `tune`. Prove: `tune metrics off` poi rilancio di
   `install.sh`, metrics resta spento; `gomemlimit` e `zram` sopravvivono a
   un reboot.
5. `update`: aggiornamento a una patch successiva (installare prima una
   versione vecchia con `K3S_VERSION`, cosa che si può fare solo su VM
   ripristinata: chiederlo all'utente). Dopo l'update `config.yaml`, le
   drop-in di tune e gli utenti sono intatti.
6. Allineamento di kubeset-lite (`~/Work/mindev/kubeset-lite`): README e
   `plan.md` chiamano `kubeset` il progetto gemello su k3s; diventa `k3set`.
   Solo i testi, commit in quel repo.

## Regole di sviluppo (da copiare in AGENTS.md)

- README sempre allineato al comportamento: comando nuovo, opzione o default
  cambiato → README nello stesso commit.
- Commit in italiano, frase breve come in kubeset-lite. Nessun riferimento a
  Claude nei commit (niente `Co-Authored-By`, niente `Generated with`).
- Push su origin (github.com/mindev-it/k3set) solo quando l'utente lo chiede.
- Comandi sui server solo sulla VM di prova.
- Nessun prompt interattivo in `install.sh` e `bin/k3set`: tutto da file,
  argomenti o variabili d'ambiente.
- Quando un comportamento di k3s o Traefik è stato verificato sulla VM,
  annotarlo in "Stato" con la versione su cui è stato provato.

## Idee rimandate

- Pod Security Admission `baseline` sui namespace creati da `grant`: oggi
  anche un utente limitato a un namespace può creare un pod con `hostPath` e
  arrivare a root sul nodo. Per farlo bene la policy deve anche impedire
  agli utenti di togliere la label dal proprio namespace. Non in questo
  giro.

## Stato

Fasi 0-5 sviluppate e provate in locale, fase 6 fatta. Fasi 1-4 provate
anche sulla VM (2026-12-08, k3s v1.37.3+k3s1, chart di Traefik 42): tutte
le prove del piano passate, prima installazione in 3 minuti, rilancio senza
modifiche in 2 secondi senza riavvii, rimozione di un API domain in 17
secondi (due riavvii). zram provato sulla VM: 512M lz4, sopravvive al
reboot insieme a gomemlimit e metrics off; ridimensionamento e `off`
funzionano. Fase 5 sulla VM ripristinata: installazione di v1.36.2+k3s1,
update di patch a v1.36.7+k3s1 (35 secondi) e di minor a v1.37.3+k3s1
(3 minuti e mezzo, chart di Traefik letto 42 dal manifest). `config.yaml`,
drop-in di gomemlimit, unit di zram e utenti intatti, l'app nel namespace
dell'utente resta su e risponde. `prune` dopo i due update toglie 507 MB.

Prove locali: container Debian 13 con systemd su Docker (vedi AGENTS.md),
k3s v1.37.3+k3s1 (canale stable al 2026-12-08), chart di Traefik 42.4.1
(Traefik 3.7). Verificato lì:

- fase 1: prima installazione (3 minuti), rilancio senza modifiche in 2
  secondi senza riavviare k3s né Traefik; node-name `k3s-local` con hostname
  `localhost`; `config.yaml` e `k3s.yaml` in 600; redirect 308 da 80 a 443;
  tentativo ACME nei log di Traefik (rifiutato perché `.test` non è un
  dominio pubblico); cambio di `ACME_EMAIL` → rollout di Traefik atteso.
- Chart 42: `ports.websecure.http.tls.certResolver` diventa
  `--entryPoints.websecure.http.tls.certResolver=letsencrypt`; un Ingress
  senza annotation ottiene il tentativo ACME. Il ramo per i chart < 39 non è
  provato (k3s recenti non li hanno).
- helm-controller mette `CONFIG_HASH` nell'env del job
  `helm-install-traefik`: `traefik_apply` attende il job con l'hash nuovo.
- Il chart di Traefik si legge da
  `/var/lib/rancher/k3s/server/manifests/traefik.yaml`: subito dopo un
  aggiornamento la HelmChart nel cluster è ancora quella vecchia (letto 40
  invece di 42 passando da 1.36 a 1.37).
- La ValidatingAdmissionPolicy va scritta coi default espliciti
  (`matchPolicy`, `namespaceSelector`, `objectSelector`, `scope`),
  altrimenti `kubectl apply` dice `configured` a ogni rilancio.
- fase 2: tutte le prove del piano. `kube-system`, `kube-public` e `default`
  li protegge già Kubernetes; la policy serve per `k3set` e
  `kube-node-lease`. Un utente per namespace può cancellare il proprio
  namespace (scritto nel README).
- **Token**: il token di una Secret `service-account-token` dipende solo dai
  nomi di Secret e ServiceAccount (niente UID né data). Ricreare la Secret
  con lo stesso nome dà lo stesso token: `rotate` non invalidava niente.
  Per questo le Secret hanno `generateName`. Il token vecchio dà
  `Unauthorized` dopo circa 10 secondi (cache dell'API server).
- fase 3: **togliere un nome** dal certificato API. Cancellare la Secret
  `k3s-serving` e `dynamic-cert.json` (come `rename-host.sh` di KWO) non
  basta: k3s ricrea subito la Secret dal certificato che ha in memoria.
  Funziona togliere dalla Secret le annotation
  `listener.cattle.io/cn-<nome>` dei nomi vecchi, cancellare
  `dynamic-cert.json` e riavviare, ma solo con k3s già avviato col
  `tls-san` nuovo (altrimenti le rimette): quindi due riavvii. Il
  certificato nuovo arriva qualche secondo dopo il riavvio. Provati
  aggiunta, rimozione, `API_DOMAINS` vuoto e ritorno. Cambio di `CLUSTER`:
  node-name invariato, kubeconfig col nome nuovo, uniti senza collisioni.
- fase 4: `status`, `prune`, `tune metrics` e `gomemlimit`, anche dopo un
  riavvio del container; `tune metrics off` resta dopo un rilancio di
  `install.sh`. `prune` toglie tutte le cartelle di binari tranne
  `current` (dopo due aggiornamenti `previous` ne lascia una orfana).
  **zram non provato**: nel container `swapon` agirebbe sull'host.
- fase 5: installazione di v1.36.2+k3s1 con `K3S_VERSION` (non finisce in
  `k3s.service.env`), update di patch a v1.36.7+k3s1 e di minor a
  v1.37.3+k3s1. `config.yaml`, drop-in di gomemlimit e utenti intatti.
- fase 6: commit 61a3a92 in kubeset-lite.

Readiness: l'`initialDelaySeconds` minimo di 300 vale solo per la
livenessProbe (il 300 sulla readiness nel CLAUDE.md di KWO è un refuso,
confermato dall'utente): il deploy deve essere rapido.

Aperto:

- Traefik 3.6+ avvisa che `SafeNaming` non è impostato (nomi dei router
  generati con lo schema vecchio). Lasciato così per non cambiare i nomi
  dei Middleware referenziati dai manifest esistenti.
- `sqlite3` aggiunto ai pacchetti di `install.sh`: serve al backup di
  `update`.
