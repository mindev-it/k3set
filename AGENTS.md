# AGENTS.md

Architettura, decisioni e stato del lavoro: `plan.md`. Comportamento e uso:
`README.md`. Leggerli entrambi prima di operare.

## Regole di sviluppo

- README sempre allineato al comportamento: comando nuovo, opzione o default
  cambiato → README nello stesso commit.
- Commit in italiano, frase breve come in kubeset-lite. Nessun riferimento a
  Claude nei commit (niente `Co-Authored-By`, niente `Generated with`).
- Push su origin (github.com/mindev-it/k3set) solo quando l'utente lo chiede.
- Comandi sui server solo sulla VM di prova (`plan.md`, "Ambiente di prova").
- Nessun prompt interattivo in `install.sh` e `bin/k3set`: tutto da file,
  argomenti o variabili d'ambiente.
- Quando un comportamento di k3s o Traefik è stato verificato sulla VM,
  annotarlo in "Stato" di `plan.md` con la versione su cui è stato provato.

## Prove in locale

Prima della VM si prova in un container Debian 13 con systemd, con Docker
(rootful) sulla macchina di sviluppo: è k3s vero, con Traefik e i pod.
Non provare lì `k3set tune zram`: `swapon` agirebbe sul kernel della
macchina di sviluppo.

```bash
# immagine (una volta): debian:trixie + systemd systemd-sysv dbus
#   ca-certificates curl iproute2 kmod procps iptables, CMD /sbin/init
docker volume create k3set-rancher
docker run -d --name k3set-vm --hostname localhost --privileged \
  --security-opt label=disable -v k3set-rancher:/var/lib/rancher \
  -v "$PWD":/srv/Work/mindev/k3set -v /lib/modules:/lib/modules:ro k3set-debian
docker exec k3set-vm bash -c 'cd /srv/Work/mindev/k3set && ./install.sh'
```

`/var/lib/rancher` sta in un volume perché l'overlayfs di containerd non
funziona sopra quello di Docker. I kubeconfig si provano dall'host con
`kubectl --server https://<ip del container>:6443 --tls-server-name <API domain>`.

ShellCheck: `docker run --rm --security-opt label=disable -v "$PWD:/mnt" -w /mnt
koalaman/shellcheck:stable -x -e SC2001,SC1090,SC2016 install.sh bin/k3set`.
