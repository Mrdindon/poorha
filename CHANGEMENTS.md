# poorha 1.0.0 — refonte

Remplace la 0.3.3. Même fichier de configuration, mêmes commandes : aucune migration.

## Essayer sans risque

```bash
tests/demo.sh                 # l'interface sur deux hôtes Proxmox simulés (rien de réel n'est touché)
tests/demo.sh status          # n'importe quelle commande, dans le même simulateur
tests/run-tests.sh            # 86 vérifications : réplication, bascule, pannes, garde-fou, interface, souris
```

Sur macOS : bash >= 4.4 et GNU coreutils (MacPorts ou Homebrew), `pip install pyte` pour les tests de l'interface.

## Ce qui change

**Interface.** Plein écran en bash pur, même allure que cms-mustgather : menu à gauche, panneau à droite,
touches en bas, ASCII seulement. Plus de whiptail. L'aperçu montre une ligne par paire, une colonne par
hôte, l'âge de la dernière copie et le détail de la paire sous le curseur. Il se rafraîchit seul.
Chaque écran commence par une explication en anglais simple (`i` la masque). Le menu des fonctions d'une
paire décrit précisément chaque fonction (« What it does ») ; la même description est sur la page de la
tâche et dans *Help*. La souris fonctionne : clic sur un menu, une ligne, un bouton, une touche de la barre
du bas ; molette ; `m` la coupe pour sélectionner du texte.

**Opérations en arrière-plan.** Réplication, bascule, activation et mise en veille lancées depuis
l'interface deviennent des tâches détachées, avec leur journal dans `/var/log/poorha/jobs/`. Elles
continuent si la fenêtre ou la session SSH se ferme (cas d'une bascule du routeur). `poorha jobs` et
`poorha log` les relisent.

**Sécurité.**
- La configuration est lue comme des données : plus de `source` ni d'`eval`, ni dans l'outil ni dans le
  garde-fou. Chaque valeur est validée avant de servir dans une commande root.
- Les entrées reçues du pair (`deploy`) et l'ancien `ha.conf` d'opnha sont analysés de la même façon.
- Fichier de configuration en 600, dossiers de journaux et d'état en 700.
- Un verrou par paire : une seule opération à la fois.
- Une restauration **refusée avant d'écrire** (cas de PVE 9.3 ce 27 novembre) laisse le jumeau tel quel :
  protection et état de marche sont remis, et le message le dit. Une restauration cassée en cours est
  signalée comme incomplète, et un jumeau verrouillé n'est plus activable.
- Conteneurs : l'archive reçue est vérifiée (`zstd -t`) avant `pct restore`.
- `_get` ne renvoie plus que les réglages connus ; les options inconnues sont refusées.

**Performance** (mesuré sur deux hôtes réels).
- `status` : 1,6 s au lieu de 5,6 s (un aller-retour par hôte, les deux en parallèle).
- Garde-fou au démarrage d'une VM : 0,15 s au lieu de 2,7 s (lecture directe des fichiers).

## Compatibilité et migration

Aucune migration : même fichier `/etc/poorha/poorha.conf`, même format, mêmes commandes internes entre
hôtes. On peut revenir à la 0.3.3 sans rien convertir.

## Fonctions reprises, déplacées ou retirées

| 0.3.3 | 1.0.0 |
|---|---|
| Menu whiptail | Interface plein écran |
| `status`, `list`, `add`, `remove`, `set`, `replicate`, `activate`, `standby`, `switch`, `guard`, `deploy`, `import-opnha` | Inchangés |
| `select` (liste à cocher) | Écran *Guests* (`poorha select` l'ouvre) |
| `config` (assistant) | Écran *Setup* ; en plus `poorha config NOM=valeur…` et `config show` |
| *VM settings* | *Pair settings* (`e` dans l'aperçu), avec « ne plus protéger » |
| — | `poorha jobs`, `poorha log` |
| Paquet `whiptail`, `pv` facultatif | Retirés : la progression vient de la restauration |

## Vérifié, pas vérifié

- Vérifié sur deux vrais hôtes (27 novembre) : `status`, l'interface, le garde-fou en
  simulation et la réplication d'un conteneur. Cette réplication a révélé un
  défaut corrigé avant la 1.0.0 : un `umask 077` global faisait échouer `vzdump` sur les conteneurs non
  privilégiés.
- Pas encore fait sur les vrais hôtes avec cette version : réplication d'une VM, bascule, activation, `deploy`.
- `deploy` n'est pas couvert par le simulateur (il touche aux clés SSH de root).
- Le verrou par paire est local à l'hôte : il n'empêche pas une opération lancée au même moment depuis l'autre.
- Le test du verrou est sauté sur macOS (pas de `flock`). `shellcheck` n'a pas été passé.
