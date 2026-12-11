# SPEC — Latch

**Latch** — gestionnaire de sessions distantes pour macOS.

Application macOS native, open source, qui ouvre en un clic une session
`mosh`/`ssh` + `tmux` sur un serveur distant, se reconnecte seule au réveil du
Mac, et s'intègre finement à Claude Code.

Ce document est la source de vérité du projet. En cas de contradiction entre ce
fichier et une demande ponctuelle, signale la contradiction avant d'agir.

### Conventions de nommage

Le nom est un loquet : ce qui s'accroche et tient. Il renvoie au `tmux attach`
sans en avoir le jargon.

| Élément | Valeur |
|---|---|
| Nom affiché | Latch |
| Dépôt | `latch` |
| Identifiant de bundle | `app.latch.Latch` (à ajuster si tu possèdes un domaine) |
| Cask Homebrew | `latch` (vérifié libre) |
| Dossier de support | `~/Library/Application Support/app.latch.Latch/` |
| Cible Xcode | `Latch` |
| Accroche | « Your sessions, still running. » |

Le verbe maison est *to latch on* : dans l'interface et les messages d'erreur,
on écrit « latch on to alex », pas « connect to alex ». Rester cohérent —
c'est ce qui donne une identité à un outil en ligne de commande.

Ne pas décliner le nom en sous-produits (`latchd`, `latch-cli`, `LatchKit`)
tant que la v0.4 n'est pas livrée.

---

## 1. Objectif

Un utilisateur clique sur une session dans la barre latérale. L'app ouvre un
terminal attaché à une session `tmux` distante, quel que soit l'état de la
connexion précédente. Il ferme son Mac, le rouvre le lendemain, et retrouve la
session exactement où il l'avait laissée — sans saisir de mot de passe et sans
action manuelle.

### Non-objectifs (ne pas construire)

- Un émulateur de terminal écrit de zéro. On embarque SwiftTerm.
- Une implémentation de SSH. On pilote les binaires `ssh` et `mosh` du système.
- Un moteur de workflow générique avec conditions et boucles.
- Une installation automatique de paquets sur le serveur distant.
- Le support de Windows ou Linux.

---

## 2. Stack technique

| Élément | Choix | Note |
|---|---|---|
| Langage | Swift 5.9+ | |
| Cible | macOS 14+, Apple Silicon seulement | ni Intel ni binaire universel |
| UI | SwiftUI, AppKit via `NSViewRepresentable` | |
| Terminal | [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT) | seule dépendance obligatoire |
| Projet | XcodeGen (`project.yml`) | pas de `.xcodeproj` versionné |
| Tests | Swift Testing ou XCTest | |
| Licence | MIT | |

**Règle sur les dépendances** : n'ajoute aucune bibliothèque tierce sans la
proposer d'abord et attendre validation. SwiftTerm est la seule pré-approuvée.

---

## 3. Architecture

Quatre couches, à garder strictement séparées. Aucune couche ne connaît la
couche au-dessus d'elle.

```
AppState / SessionStore      état, persistance JSON, trousseau
        ↓
CommandBuilder               modèle → chaîne de commande unique
        ↓
ConnectionDriver             lance un binaire dans un PTY, expose des octets
        ↓
TerminalPane                 SwiftTerm branché sur le flux
```

### 3.1 `PTYProcess`

Encapsule `forkpty(3)`. Responsabilités :

- Ouvrir un PTY, `fork`, `execv("/bin/sh", ["-c", command])` dans l'enfant.
- Exposer le descripteur maître, le PID, un flux d'octets entrants.
- `resize(rows:cols:)` via `TIOCSWINSZ`.
- Détecter la mort du process (`waitpid` sur une file dédiée) et publier un
  état `.exited(code:)`.
- `terminate()` propre : `SIGHUP` puis `SIGKILL` après 2 s.

Pas de logique métier ici. Cette classe ne sait pas ce qu'est ssh.

### 3.2 `ConnectionDriver`

Protocole avec trois implémentations : `MoshDriver`, `SSHDriver`, `LocalDriver`.
Chacune construit une commande et délègue à `PTYProcess`.

```swift
protocol ConnectionDriver {
    var state: AnyPublisher<ConnectionState, Never> { get }
    func connect(_ shortcut: Shortcut) throws
    func disconnect()
    func send(_ data: Data)
}

enum ConnectionState {
    case idle, connecting, connected, reconnecting
    case degraded(reason: String)
    case failed(Error)
}
```

`MoshDriver` utilise le binaire embarqué dans le bundle (voir §7), pas celui du
`PATH`.

### 3.3 `CommandBuilder`

Fonction pure, entièrement testable, qui transforme un `Shortcut` en une seule
chaîne. C'est le cœur du projet — écris les tests avant le code.

### 3.4 `TerminalPane`

`NSViewRepresentable` autour de `TerminalView` de SwiftTerm. Reçoit un
`ConnectionDriver`, écrit les frappes dedans, affiche les octets reçus.

---

## 4. Modèle de données

Persisté en JSON dans
`~/Library/Application Support/app.latch.Latch/shortcuts.json`.
**Aucun secret dans ce fichier.**

```swift
struct Shortcut: Codable, Identifiable {
    var id: UUID
    var name: String              // "API · Claude"
    var preflight: [Preflight]    // commandes locales, ordre significatif
    var connection: Connection    // exactement une, non supprimable
    var windows: [TmuxWindow]     // fenêtres tmux, ordre significatif
    var customCommand: String?    // si non nil, remplace tout le reste
}

struct Preflight: Codable, Identifiable {
    var id: UUID
    var label: String
    var command: String           // exécutée localement via /bin/sh -c
    var failureIsFatal: Bool      // sinon : avertir et continuer
}

struct Connection: Codable {
    var transport: Transport
    var host: String              // alias ~/.ssh/config de préférence
    var jumpHost: String?         // -J, seulement si transport == .sshJump
    var tmuxSession: String       // "api"
    var workingDirectory: String? // "~/api"
    var initialCommand: InitialCommand
    var extraArgs: String?        // "--model opus --permission-mode acceptEdits"
    var keepShellOnExit: Bool     // ajoute "; exec $SHELL"
    var controlMode: Bool         // tmux -CC (incompatible mosh, voir §5)
}

enum Transport: String, Codable {
    case mosh, ssh, sshJump, eternalTerminal, local
}

enum InitialCommand: Codable, Equatable {
    case shell                    // rien
    case claude
    case claudeContinue           // claude --continue
    case claudeResume             // claude --resume
    case custom(String)
}

struct TmuxWindow: Codable, Identifiable {
    var id: UUID
    var name: String              // "logs"
    var command: String           // "journalctl -fu api"
}
```

### Serveurs

Séparés des raccourcis, pour que plusieurs raccourcis partagent un hôte :

```swift
struct Server: Codable, Identifiable {
    var id: UUID
    var name: String              // "alex"
    var sshAlias: String          // entrée Host de ~/.ssh/config
    var probe: ProbeResult?       // mis en cache, voir §6
    var probedAt: Date?
    var vpnID: UUID?              // VPN à monter avant toute connexion, voir §16
}
```

---

## 5. Construction de la commande

### Règle générale

```
<transport> <préfixe tmux> 'commande initiale[; exec $SHELL]'
```

Exemples attendus, à couvrir par des tests :

```bash
# mosh + claude, avec dossier de travail.
# mosh exécute la commande distante SANS shell : personne ne développerait
# `~/api` côté serveur, et le shell local le développerait avec le répertoire
# personnel du Mac. D'où le `sh -c`, et seulement quand un chemin l'exige.
mosh alex -- sh -c "tmux new -A -s api -c ~/api 'claude; exec \$SHELL'"

# ssh + reprise de conversation
ssh -t alex "tmux new -A -s api -c ~/api 'claude --continue; exec \$SHELL'"

# ssh via bastion
ssh -t -J bastion alex "tmux new -A -s api"

# shell seul, pas de dossier
mosh alex -- tmux new -A -s dev

# local, sans connexion
tmux new -A -s notes -c ~/notes
```

### Points non négociables

- `tmux new -A -s <session>` : attache si la session existe, la crée sinon.
  **Ne jamais écrire de logique conditionnelle « la session existe-t-elle ? »**
  — `-A` s'en charge, et c'est ce qui rend la reconnexion triviale.
- `ssh` exige `-t` (allocation de TTY). Sans lui, tmux refuse de démarrer.
- `mosh` sépare ses arguments de la commande distante par `--`.
- La commande initiale n'est exécutée **qu'à la création** de la session. Aux
  lancements suivants, `-A` attache et l'ignore. C'est voulu.
- `keepShellOnExit` ajoute `; exec $SHELL` pour que la session tmux survive à
  la sortie de `claude`.
- `controlMode` (`tmux -CC`) : refuser la combinaison avec `mosh` au niveau du
  modèle, avec un message clair dans l'interface. Ne pas l'autoriser puis
  échouer à l'exécution.

### Échappement

Le point le plus fragile du projet. Écris une fonction dédiée et teste-la avec
des noms de session et des dossiers contenant espaces, apostrophes, `$` et `"`.
Un raccourci mal formé ne doit jamais être exécuté : préfère une erreur de
validation à une commande approximative.

---

## 6. Sonde du serveur et dégradation

À la première connexion à un hôte, un seul aller-retour :

```bash
ssh <alias> 'command -v tmux mosh-server claude; tmux -V 2>/dev/null; . /etc/os-release 2>/dev/null && echo $ID'
```

Résultat mis en cache dans `Server.probe`, avec invalidation manuelle depuis
l'interface et expiration après 7 jours. Un hôte dégradé est sondé à nouveau à
chaque connexion : un outil installé à la main ne doit pas attendre une semaine.

### Cascade de dégradation

| État du serveur | Comportement |
|---|---|
| tmux + mosh | commande nominale |
| tmux seul | bascule sur `ssh -t`, bandeau non bloquant proposant mosh |
| aucun des deux | `ssh -t <alias>` sur un shell nu, bandeau signalant que la session ne survivra pas |

**La connexion réussit toujours, même dégradée.** Aucune modale bloquante avant
d'avoir donné accès au serveur. Le bandeau est cliquable et ouvre le panneau
d'amélioration décrit ci-dessous.

**Interdits** : `sudo -S` avec un mot de passe injecté, `sshpass`, toute
installation silencieuse.

### Panneau d'amélioration du serveur

Ouvert depuis le bandeau, ou depuis les réglages du serveur. Ce n'est pas une
modale bloquante : la session reste utilisable derrière.

Contenu, de haut en bas :

1. **Diagnostic** — une ligne par outil, avec son état : `tmux 3.4 ✓`,
   `mosh-server absent ✗`. Les versions viennent de la sonde du §6.
2. **Conséquence en une phrase**, pas de jargon : « sans mosh, la session se
   fige après une mise en veille et doit être relancée à la main ».
3. **Commande exacte**, en mono, sélectionnable, construite à partir du champ
   `ID` de `/etc/os-release` :

| `ID` détecté | Commande proposée |
|---|---|
| `debian`, `ubuntu`, `raspbian`, `linuxmint`, `pop` | `sudo apt install -y tmux mosh` |
| `fedora`, `rhel`, `centos`, `rocky`, `almalinux` | `sudo dnf install -y tmux mosh` |
| `arch`, `manjaro`, `endeavouros` | `sudo pacman -S --noconfirm tmux mosh` |
| `alpine` | `sudo apk add tmux mosh` |
| `opensuse*`, `sles` | `sudo zypper install -y tmux mosh` |
| `freebsd` | `sudo pkg install -y tmux mosh` |
| inconnu ou vide | pas de commande : afficher les paquets requis (`tmux`, `mosh`) et un lien vers la doc, avec un champ libre où l'utilisateur écrit sa propre commande |

   N'inclure que les paquets réellement manquants. Si seul mosh manque, la
   commande ne doit pas réinstaller tmux.

   **Claude Code a sa propre ligne**, séparée du bloc des paquets de
   distribution : il n'est dans aucun gestionnaire de paquets. La commande est
   `curl -fsSL https://claude.ai/install.sh | bash`, et surtout **sans `sudo`** —
   l'installeur officiel refuse de tourner sous sudo et pose le binaire dans
   `$HOME/.local/bin`, ce qui renvoie directement au piège du `PATH` décrit plus
   bas.

4. **Note pare-feu**, affichée uniquement si mosh fait partie des paquets à
   installer : mosh a besoin des ports UDP 60000–61000, avec la commande `ufw`
   correspondante en second bloc, présentée comme optionnelle.
5. **Deux boutons** :
   - `Copier` — copie la commande, sans rien exécuter. C'est l'action par
     défaut et la plus sûre.
   - `Exécuter dans un panneau` — ouvre un nouvel onglet terminal sur cet hôte,
     y écrit la commande **sans l'exécuter**, et laisse le curseur en fin de
     ligne. L'utilisateur appuie lui-même sur Entrée et tape son mot de passe
     sudo dans un vrai TTY. L'app ne lit ni ne stocke ce mot de passe.

Après la fermeture du panneau, invalider le cache de la sonde pour cet hôte et
la relancer, afin que le bandeau disparaisse tout seul si l'installation a
réussi. Si elle a échoué, le bandeau reste et le panneau rouvre sur le même
diagnostic — ne pas afficher de confirmation de succès qu'on n'a pas vérifiée.

Prévoir une case « ne plus proposer pour cet hôte », stockée sur le `Server`.
Un serveur géré par quelqu'un d'autre ne sera jamais amélioré, et redemander à
chaque connexion est le meilleur moyen de faire désinstaller l'app.

### Piège connu

`mosh-server` et `claude` doivent être trouvables dans un shell **non
interactif**. Si la sonde ne les trouve pas alors qu'ils fonctionnent en
session, c'est que le `PATH` est défini dans `~/.bashrc` au lieu de
`~/.profile` / `~/.zshenv`. Mentionne-le dans le message d'erreur — c'est le
support n°1 attendu.

---

## 7. Binaire mosh embarqué

`mosh-client` est compilé et placé dans `Latch.app/Contents/MacOS/mosh-client`.
L'app l'invoque par chemin absolu, jamais via le `PATH`. Objectif : ne pas
exiger Homebrew de l'utilisateur.

Note la version embarquée dans le README — mosh est sensible aux écarts de
version entre client et serveur.

Aucun binaire n'est requis côté Mac pour tmux : tmux ne tourne que sur le
serveur.

`openvpn` est embarqué de la même façon, pour les hôtes derrière un VPN (§16).

---

## 8. Reconnexion et cycle de vie

```swift
NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
) { _ in sessionStore.reconnectAll() }
```

- `didSleepNotification` → marquer les sessions `.reconnecting`, ne rien tuer.
- `didWakeNotification` → pour chaque session, vérifier si le process est
  vivant. S'il l'est (cas normal avec mosh), ne rien faire. S'il est mort,
  relancer **exactement la même commande** : `-A` fait le reste.
- Backoff exponentiel plafonné à 30 s, avec annulation si l'utilisateur ferme
  l'onglet.
- Jamais de reconnexion silencieuse en boucle sur un échec d'authentification :
  après 3 échecs, passer en `.failed` et attendre une action.

---

## 9. Interface

### 9.1 Fenêtre principale

- Barre de titre transparente (`titlebarAppearsTransparent`,
  `titleVisibility = .hidden`), feux de circulation atténués au repos.
- `~/.ssh/config` n'est **pas** obligatoire : `alex@192.168.1.10` suffit dans le
  champ « Hôte », et ssh essaie de lui-même les clés par défaut du Mac. Les
  champs `Port` et `Clé` ne servent qu'aux cas où ces valeurs par défaut ne
  conviennent pas ; laissés vides, la commande reste celle du §5.
- L'hôte d'une connexion est un **alias** de `~/.ssh/config`, pas une adresse.
  L'écran du builder affiche donc, sous le champ, où cet alias mène réellement
  (`ssh -G` : utilisateur, hôte, port) et un lien vers le fichier qui en décide.
  Sans ça, personne ne sait d'où sort l'adresse ni où la changer — alors que le
  §14 prévient qu'elle bouge.
- Barre latérale ~180 px, **sans bordure** — la séparation se fait par le vide.
  Serveurs en gras, sessions tmux indentées en mono en dessous. Pastille d'état
  par serveur : vert (connecté), ambre (veille / dégradé), gris (hors ligne).
- Pas de barre d'onglets : elle doublait la barre latérale, qui ouvre une
  session ou ramène son terminal au premier plan. La pastille de connexion
  d'un terminal ouvert est sur la ligne de sa session ; ⌘W et « Déconnecter »
  ferment le terminal sans toucher à tmux. Les terminaux que Latch ouvre sans
  raccourci (installeur, clé) ont leur section « Panneaux », en bas.
- Zones : la place des terminaux se découpe en zones, chacune avec son
  terminal — des hôtes différents côte à côte, ce que tmux ne sait pas faire.
  Tout se fait à la souris, avec des actions visibles ; les raccourcis sont en
  plus, rappelés dans les infobulles.
  - En haut à droite, les dispositions : un, deux côte à côte, deux
    superposés, quatre, six (3 × 2) et huit (4 × 2). Grisées si chaque
    colonne aurait moins de 220 points.
  - Chaque zone a sa barre de titre (session, hôte) et ses actions :
    verrouiller (⌥⌘L), couper à droite (⌘D), en dessous (⇧⌘D), agrandir
    (⇧⌘↩), fermer (⌘W). Seule à l'écran, elle n'a ni cadre ni barre : ses
    actions sont dans la bande du haut. Les séparateurs sont des vues
    AppKit : une vue SwiftUI transparente compterait pour du fond, et glisser
    déplacerait la fenêtre.
  - Un clic dans la barre latérale affiche la session dans la zone active ;
    verrouillée, dans la dernière zone non verrouillée ; tout verrouillé, la
    plus grande zone se coupe. « Ouvrir à côté » (bouton au survol, ⌥-clic)
    coupe la zone active.
  - Glisser une session sur une zone : au centre elle la remplace (refusé si
    la zone est verrouillée), sur un bord elle la coupe de ce côté.
  - Un terminal n'est jamais dans deux zones : déjà à l'écran, il est
    déplacé. Fermer une zone le laisse connecté hors de l'écran ;
    « Déconnecter » le ferme et vide sa zone.
  - Une zone vide liste les terminaux ouverts, puis les raccourcis.
  - Plusieurs fenêtres d'une même session, chacune dans sa zone. La fenêtre
    courante appartient à la session tmux, pas au client : deux terminaux
    attachés à la même session montrent toujours la même. Une zone qui veut
    une autre fenêtre reçoit donc une **vue** : une session groupée,
    `tmux new -A -s <session>~2 -t <session>`, qui partage fenêtres et
    programmes mais garde sa fenêtre courante. `destroy-unattached` l'efface
    dès que son terminal se détache ; la souris (option de session, non
    partagée dans un groupe) y est rallumée. Les vues ne figurent ni parmi
    les sessions orphelines ni dans la barre latérale.
    - Clic sur une fenêtre : sa zone si elle est à l'écran ; sinon la zone
      de la session la plus récemment utilisée et non verrouillée bascule
      dessus ; sinon un terminal de la session hors de l'écran ; sinon une
      vue. Une zone verrouillée garde sa fenêtre.
    - Glisser une fenêtre, ou « Ouvrir à côté » (bouton au survol, ⌥-clic) :
      même règle de dépôt qu'une session ; la zone d'arrivée bascule si elle
      montre déjà la session, sinon un terminal libre de la session ou une
      vue s'y affiche.
    - La barre de titre d'une zone donne la fenêtre affichée ; dans la barre
      latérale, une fenêtre à l'écran est en clair, celle de la zone active
      surlignée.
    - Un terminal caché ne dicte pas la taille d'une fenêtre. tmux donne à
      une fenêtre la taille du dernier client qui a reçu une frappe ou changé
      de taille (`window-size latest`), caché ou non. Chaque terminal laisse
      donc son tty dans `@latch-client` en s'attachant, et Latch lui pose
      `refresh-client -f ignore-size` quand il sort de l'écran, `!ignore-size`
      quand il y revient — et de nouveau après une reconnexion.
  - Pendant qu'on glisse un séparateur, l'hôte ne reçoit que la taille
    finale ; double-clic : parts égales.
- Zone terminal : padding 18–22 px, interligne 1,25 (multiplicateur de la
  hauteur de ligne de la police).
- Barre d'état basse, très discrète : état Claude Code, branche git, diff,
  latence.

### 9.2 Écran du builder

Étapes empilées et réordonnables, une carte par étape :

1. **Pré-vol** — badge « local », supprimable, réordonnable entre elles.
2. **Connexion** — une seule, **non supprimable** (pas d'icône corbeille),
   dépliable, contient les champs du §4.
3. **Fenêtres** — supprimables, réordonnables entre elles.

Le glisser-déposer est contraint : un pré-vol ne peut pas passer après la
connexion, une fenêtre ne peut pas passer avant. Refuse le drop plutôt que de
désactiver la poignée.

En bas, l'aperçu de la commande générée, **éditable**. Si l'utilisateur le
modifie, `customCommand` est renseigné et le formulaire passe en mode
« personnalisé » avec un bouton pour revenir au mode assisté.

Contenu des sélecteurs :

- **Transport** : mosh (défaut) · ssh · ssh via rebond · Eternal Terminal · local
- **À la création** : shell seul · claude · claude --continue · claude --resume ·
  commande personnalisée…

### 9.3 Thème

Palette par défaut « braise », charbon chaud plutôt que gris neutre :

```
fond          #17130F
surface       #1D1813
surface haute #241D18
bordure       #2A231D / #3A302A
texte         #EDE4D8
texte faible  #7C6F63
texte discret #57493F
accent        #C89B6A   (ambre)
succès        #8FB09A   (sauge)
violet        #B3A0D6   (Claude Code)
```

Prévoir l'import de thèmes au format base16 ou iTerm2 dès la v0.2 — ne pas
inventer un format maison.

Typographie : police mono configurable, défaut JetBrains Mono avec repli sur SF
Mono. Largeur de cellule dérivée de l'avance d'un glyphe de référence, jamais
des métriques globales de la police — SwiftTerm le fait déjà, à partir du
glyphe « W ».

Les ligatures ne sont pas réglables : SwiftTerm dessine glyphe par glyphe sur
une grille de cellules et n'expose aucun réglage. Rien à activer tant que
l'émulateur ne le permet pas.

---

## 10. Intégration Claude Code

Claude Code tourne **sur le serveur**, pas sur le Mac. Tout passe par le tunnel.

### v0.3 — Hooks (priorité haute, effort faible)

Un hook côté serveur écrit chaque événement en JSON sur une socket Unix ou un
fichier ; l'app le lit via une connexion ssh secondaire persistante.

Événements exploités : `SessionStart`, `PreToolUse`, `PostToolUse`,
`SessionEnd`. Utilisations dans l'app :

- indicateur « Claude Code actif » dans la barre latérale et la barre d'état ;
- fichier en cours de modification, affiché en direct ;
- notification macOS + rebond du Dock quand une tâche se termine ou qu'une
  permission est attendue.

Fournir un script d'installation du hook, exécuté depuis l'app avec
confirmation explicite de l'utilisateur.

### v0.4 — Serveur MCP (différenciateur)

Exposer l'app à Claude Code : ouvrir un panneau, lancer une commande dans un
split, afficher un fichier. Une centaine de lignes suffisent.

### Plus tard — headless

Pour les panneaux latéraux qui n'ont pas besoin d'un terminal (« explique ce
diff ») :

```bash
claude -p "<prompt>" --output-format json --json-schema '<schema>'
```

Le résultat structuré arrive dans le champ `structured_output` ; le champ
`result` contient le texte. Pour du streaming, `--output-format stream-json`
avec `--verbose` et `--include-partial-messages`, chaque ligne étant un objet
JSON, la dernière étant un message `result`.

⚠️ `--bare` accélère le démarrage mais ne lit ni les identifiants OAuth ni le
trousseau : il exige `ANTHROPIC_API_KEY`. Les fonctions headless sont donc
facturées à l'usage API, pas sur l'abonnement. Signale-le clairement dans
l'interface avant la première utilisation.

### v2 — Permissions natives

Remplacer le prompt ASCII par une feuille macOS avec diff coloré, via
`--input-format stream-json` bidirectionnel, ou un démon Node/Python utilisant
l'Agent SDK côté serveur. **Ne pas commencer par là.** La case « ne plus
demander » doit écrire une règle dans `permissions.allow` côté serveur, jamais
garder l'état localement.

---

### Sessions tmux sans raccourci

`tmux new -A` ne ferme jamais rien — c'est ce qui fait tenir la promesse du §1 —
mais les sessions s'accumulent alors sur le serveur. Elles apparaissent de deux
façons : un raccourci renommé qui abandonne l'ancienne derrière lui, ou une
session ouverte à la main.

Latch les **montre** dans la barre latérale, en retrait et grisées, avec leur
âge et leur nombre de fenêtres, et propose au clic droit de créer un raccourci
dessus ou de les fermer, avec confirmation. Elle n'en ferme **jamais** une
d'elle-même, et surtout pas sur un critère d'âge : derrière un nom oublié peut
tourner un travail qui compte, et tmux ne dit pas la différence entre une
session abandonnée et une session qui travaille sans personne.

Renommer la session tmux d'un raccourci déclenche un `tmux rename-session` sur
l'hôte plutôt que d'en créer une neuve à côté : le travail suit le raccourci,
et l'orpheline n'est pas fabriquée.

Retirer un serveur de la barre latérale ne touche à rien sur l'hôte — ni
sessions, ni clés, ni hooks — et n'exige donc pas d'avoir rangé ses orphelines
d'abord.

### Fenêtres déclarées

Les fenêtres d'un raccourci décrivent ce que la session **doit** avoir. À chaque
connexion, celles qui manquent sont créées, par nom ; les autres sont laissées
telles quelles, et aucune n'est jamais fermée. Les créer seulement à la création
de la session rendait la section inutilisable : en ajouter une à un raccourci
déjà utilisé ne produisait rien.

Dans la barre latérale, une fenêtre se renomme, se ferme et se double sur place :
tmux est la source de vérité, l'app n'en est que la télécommande.

Ces gestes ne vivent pas que dans le menu contextuel, que personne ne trouve :
au survol, la ligne d'une session montre un `+` qui y ajoute une fenêtre — en
ouvrant la session d'abord si elle ne l'est pas — et chaque fenêtre une `×`
qui la ferme. Un shell nu se ferme sans question ; dès que quelque chose y
tourne, on confirme. Au clavier, ⌘T ajoute une fenêtre à la session au premier
plan, ⇧⌘] et ⇧⌘[ passent à la suivante ou à la précédente.

Le chemin qui rend la section utile est l'inverse de celui qu'on imagine : on
crée la fenêtre quand on en a besoin — depuis la session, ou avec `Ctrl-b c` —
puis « Ajouter au raccourci » la fait revenir aux prochaines connexions. On
déclare ce qu'on a trouvé utile, au lieu de deviner à l'avance.

## 11. Sécurité

- Authentification par clé uniquement. Le fichier de config ne contient jamais
  de secret.
- Si un mot de passe est indispensable : lecture depuis le trousseau
  (`kSecClassInternetPassword`), écriture **sur le PTY** après détection du
  prompt, jamais en argument de commande. Prévoir plusieurs motifs de prompt
  (`password:`, `Mot de passe :`) et un délai d'attente. Sans mot de passe au
  trousseau, Latch le demande à l'apparition du prompt, avec « Garder dans le
  trousseau » ; annuler laisse l'utilisateur répondre dans le terminal. Un
  prompt qui revient après une réponse du trousseau veut dire qu'elle a été
  refusée : elle est oubliée et la question reposée, jamais rejouée.
- `sshpass` est explicitement interdit.
- Proposer un bouton « configurer une clé pour cet hôte » qui exécute
  `ssh-keygen` puis `ssh-copy-id` dans un panneau visible.
- Le VPN (§16) est le seul endroit où Latch obtient root : par la fenêtre
  d'administration de macOS, sur un binaire vérifié en root et une
  configuration assainie.

---

## 12. Feuille de route

Livre une version fonctionnelle à chaque étape. Ne commence pas la suivante
avant que la précédente compile, passe ses tests et soit utilisable.

### v0.1 — Ça marche

Une fenêtre, un `TerminalPane`, un `PTYProcess` qui lance une commande codée en
dur. Critère d'acceptation : `mosh alex -- tmux new -A -s api` s'ouvre,
`vim` et `htop` s'affichent correctement, le redimensionnement fonctionne.

### v0.2 — C'est une app

`SessionStore` + JSON, barre latérale avec serveurs et sessions, onglets,
`CommandBuilder` complet avec tests, écran du builder, thème, import de thèmes
base16 et iTerm2 (§9.3), sonde serveur et cascade de dégradation (§6).

### v0.3 — C'est utile

`MoshDriver` avec binaire embarqué, reconnexion au réveil, hooks Claude Code.

Le §10 ne cite que `SessionStart`, `PreToolUse`, `PostToolUse` et `SessionEnd`.
Deux autres événements sont indispensables à ce que le même paragraphe demande
— prévenir « quand une tâche se termine ou qu'une permission est attendue » :
`Stop` marque la fin d'une réponse, et `Notification` porte le motif
`permission_prompt`. S'y ajoute `UserPromptSubmit`, sans lequel le témoin reste
sur « à toi » pendant que Claude travaille à la réponse. Les sept sont installés.

Un hôte peut faire tourner plusieurs Claude : l'état est tenu par session
Claude, pas par hôte. Le hook ajoute `$TMUX_PANE` à chaque événement, et
l'inspecteur tmux relève la fenêtre de chaque panneau : le témoin se pose sur
la fenêtre où tourne Claude, et le serveur montre le plus pressant de ses
fenêtres. La ligne d'une session ne répète pas le témoin de ses fenêtres
listées : il passerait pour celui d'un autre Claude. Un hook plus ancien, sans
panneau, se rattache encore à sa session par le répertoire, et son témoin
reste sur la ligne de la session.

mosh étant sous GPL-3.0-or-later, chaque release publie à côté du `.dmg` les
sources exactes du `mosh-client` embarqué et le script qui l'a compilé. Latch,
sous MIT, se contente de le lancer comme exécutable séparé.

### v0.4 — C'est distinctif

Les vraies fenêtres tmux dans la barre latérale, serveur MCP.

Le §12 disait « `tmux -CC` » pour les fenêtres. Le mode contrôle impose
d'implémenter le protocole, de démultiplexer `%output` vers plusieurs vues et de
refaire toute la couche de rendu. Interroger tmux — `tmux list-windows -a -F`,
en boucle sur la connexion ssh secondaire qui existe déjà — donne la même barre
latérale sans toucher au terminal. Le mode contrôle reste possible plus tard,
comme ajout et non comme prérequis.

Le serveur MCP tourne sur le Mac et Claude Code sur le serveur : le pont est un
`-R` porté par la connexion des hooks. Il n'écoute que sur `127.0.0.1` et exige
un jeton tiré à chaque lancement — un serveur local capable d'ouvrir des
terminaux ne se laisse pas sans serrure.

### Plus tard — VPN

Montée d'un tunnel OpenVPN avant la connexion aux hôtes qui l'exigent (§16).

---

## 13. Qualité et dépôt

- Tests unitaires obligatoires sur `CommandBuilder` et l'échappement. Le reste
  au jugé.
- `project.yml` (XcodeGen), pas de `.xcodeproj` versionné.
- README avec une capture d'écran dès le premier commit.
- GitHub Actions : build + tests sur chaque PR ; sur tag, build, signature,
  notarisation et publication d'un `.dmg`.
- Note dans le README que la notarisation exige un compte développeur Apple
  (99 €/an) et que, sans elle, le premier lancement demande clic droit →
  Ouvrir.

---

## 14. Environnement de test

Serveur de référence : `alex@192.168.1.10`, alias ssh `alex`, clé ed25519
déjà installée, connexion sans mot de passe fonctionnelle.

L'IP est attribuée par DHCP : le README doit recommander une réservation dans le
routeur, un nom mDNS (`alex.local`), ou Tailscale pour un accès hors du réseau
local.

---

## 15. Consignes de travail

- Pose des questions avant de coder si une décision structurante n'est pas
  tranchée ici.
- Un commit par sous-étape cohérente, message en anglais, format conventionnel.
- Après chaque étape de la feuille de route : compile, lance les tests, et
  décris en trois lignes ce qui est testable manuellement.
- N'invente pas d'API SwiftTerm — lis le code source du paquet dans
  `.build/checkouts/` avant d'utiliser une classe que tu ne connais pas.
- Si une contrainte de ce document rend une étape impossible, dis-le au lieu de
  contourner silencieusement.

---

## 16. VPN avant la connexion

Certains hôtes ne sont joignables qu'à travers un VPN. Latch monte le tunnel
OpenVPN lui-même, avant toute connexion à l'hôte, au lieu d'exiger un client
VPN séparé ouvert à la main.

### Principes

- **Le VPN se rattache au serveur, pas au raccourci.** La sonde (§6), les hooks
  et l'inspecteur tmux ouvrent eux aussi des connexions ssh vers l'hôte : tous
  ont besoin du tunnel. Tous les raccourcis d'un hôte en profitent, commande
  personnalisée comprise. Le transport local n'en a jamais.
- **Un tunnel par VPN, partagé.** Plusieurs serveurs peuvent passer par le même
  VPN ; il n'est monté qu'une fois.
- **`openvpn` est embarqué**, comme `mosh-client` (§7) : rien à installer.
- **Pas de démon privilégié en v1.** L'élévation passe par la fenêtre
  d'administration de macOS, une fois par montée. Un démon `SMAppService`
  pourra la remplacer sans toucher au reste.

### Modèle

Persisté dans `shortcuts.json`, à côté des serveurs. **Aucun secret.**

```swift
struct VPN: Codable, Identifiable {
    var id: UUID
    var name: String              // "Bureau"
    var configPath: String        // le .ovpn de l'utilisateur, `~` accepté
    var username: String?         // si le profil exige auth-user-pass
}

struct Server {
    // … champs du §4
    var vpnID: UUID?              // nil : hôte joignable directement
}
```

Le mot de passe VPN et la phrase de passe d'une clé privée vivent dans le
trousseau (`kSecClassGenericPassword`, service `app.latch.Latch.vpn`, compte
`<id du VPN>`). Ils ne passent jamais en argument de commande, ni sur disque :
Latch les donne à `openvpn` par son interface de pilotage.

### Binaire embarqué

`Scripts/build-openvpn.sh` compile `openvpn` 2.6, version figée, avec OpenSSL,
LZO et LZ4 liés statiquement, pour arm64. Le binaire est placé dans
`Latch.app/Contents/MacOS/openvpn`, à côté du script DNS
`Latch.app/Contents/Resources/latch-vpn-dns.sh`. Les deux sont signés avec le
bundle.

OpenVPN est sous GPLv2 : chaque release publie, à côté du `.dmg`, les sources
exactes d'OpenVPN et de ses dépendances, et le script qui les a compilées —
comme pour mosh.

Les sommes SHA-256 du binaire et du script sont calculées par la CI et écrites
dans l'`Info.plist` (`LatchOpenVPNSHA256`, `LatchVPNDNSScriptSHA256`) avant la
signature, qui les scelle.

### Montée du tunnel

Avant la sonde, le pré-vol et la connexion, si le serveur a un VPN :

1. Latch interroge l'interface de pilotage du VPN. S'il répond `CONNECTED`,
   on passe directement à la connexion.
2. Sinon, Latch prépare la configuration (voir « Configuration assainie ») et
   demande l'élévation par `NSAppleScript`, `do shell script … with
   administrator privileges`. La fenêtre est celle de macOS, au nom de Latch.
3. La commande exécutée en root, construite par une fonction pure et testée
   comme le `CommandBuilder` :

   ```sh
   D="/Library/Application Support/app.latch.Latch"
   install -d -o root -g wheel -m 755 "$D" "$D/vpn" /var/run/app.latch.Latch
   install -o root -g wheel -m 755 '<bundle>/Contents/MacOS/openvpn' "$D/openvpn"
   install -o root -g wheel -m 755 '<bundle>/…/latch-vpn-dns.sh' "$D/latch-vpn-dns.sh"
   # Vérifiés sur les copies appartenant à root, jamais avant de les lancer
   # depuis le bundle : entre la vérification et l'exécution, la copie ne peut
   # plus changer.
   [ "$(shasum -a 256 "$D/openvpn" | cut -d' ' -f1)" = '<hash attendu>' ] || exit 90
   [ "$(shasum -a 256 "$D/latch-vpn-dns.sh" | cut -d' ' -f1)" = '<hash attendu>' ] || exit 90
   umask 077
   cat > "$D/vpn/<id>.ovpn" <<'LATCH_OVPN'
   <configuration assainie>
   LATCH_OVPN
   exec "$D/openvpn" --config "$D/vpn/<id>.ovpn" \
       --daemon latch-vpn-<id> \
       --writepid /var/run/app.latch.Latch/<id>.pid \
       --management /var/run/app.latch.Latch/<id>.sock unix \
       --management-client-user <utilisateur> \
       --management-hold --management-query-passwords \
       --auth-retry interact \
       --script-security 2 \
       --up "$D/latch-vpn-dns.sh" --down "$D/latch-vpn-dns.sh" \
       --up-restart
   ```

   Un code 90 signifie « binaire modifié » : Latch l'affiche comme tel, sans
   relancer.
4. Latch se connecte au socket, active `state on` et `log on`, fournit les
   identifiants à chaque `>PASSWORD:Need …`, puis libère le tunnel par
   `hold release`.
5. La connexion à l'hôte attend l'état `CONNECTED`, 60 s au plus. Au-delà, ou
   sur `AUTH_FAILED`, échec affiché avec les dernières lignes du journal reçues
   par le socket, et rien n'est lancé vers l'hôte.

Annuler la fenêtre d'administration annule la connexion : pas de tentative
directe, l'hôte n'est de toute façon pas joignable.

### Configuration assainie

Le `.ovpn` appartient à l'utilisateur, donc modifiable par n'importe quel
programme qui tourne en son nom. Exécuté tel quel par root, il permettrait
d'obtenir root : `up /chemin/quelconque` suffit. Latch le relit donc à chaque
montée et refuse — sans corriger en silence — tout profil qui contient une
directive capable d'exécuter du code ou de déplacer les fichiers de root :

- scripts : `up`, `down`, `route-up`, `route-pre-down`, `ipchange`,
  `tls-verify`, `auth-user-pass-verify`, `client-connect`,
  `client-disconnect`, `learn-address`, `script-security`, `up-restart`,
  `dns-updown`, `iproute` ;
- code chargé dans le processus : `plugin`, `engine`, `providers`,
  `pkcs11-providers` ;
- fichiers écrits, détachement, répertoire : `daemon`, `log`, `log-append`,
  `writepid`, `status`, `cd`, `chroot`, `tls-export-cert`, `replay-persist`,
  `ifconfig-pool-persist`, `inetd` ;
- inclusion d'un autre fichier : `config` ;
- variables passées aux scripts : `setenv`, sauf `setenv opt …` qui n'en pose
  aucune — avec le `/bin/sh` de macOS, une variable `BASH_FUNC_…` remplacerait
  une commande du script DNS, exécuté en root ;
- `management*`, Latch posant sa propre interface de pilotage.

Sont aussi refusés, faute de pouvoir les intégrer : `capath` et
`crl-verify … dir` (des dossiers), `askpass <fichier>` et
`http-proxy … <fichier>`. Les blocs `<…>` inconnus sont refusés ; le contenu de
`<connection>` est relu comme le reste du profil.

Le message nomme la directive et la ligne. Les fichiers référencés (`ca`,
`cert`, `key`, `tls-auth`, `tls-crypt`, `auth-user-pass`…) sont intégrés dans
la configuration sous forme de blocs `<ca>…</ca>`, lus par Latch avec les
droits de l'utilisateur : root n'ouvre aucun chemin choisi par le profil.
`auth-user-pass <fichier>` est ramené à `auth-user-pass` seul, les identifiants
venant du trousseau.

Le texte assaini est ce qui part dans la commande root : ce que root exécute
est exactement ce que Latch a validé.

### DNS

`openvpn` ne règle pas le DNS de macOS. `latch-vpn-dns.sh` lit les
`foreign_option_N` poussées par le serveur VPN :

- `dhcp-option DOMAIN` présent → résolution partagée : la clé
  `State:/Network/Service/app.latch.Latch.<dev>/DNS` de `scutil` reçoit les
  serveurs et `SupplementalMatchDomains`. Seuls ces domaines passent par le DNS
  du VPN.
- `dhcp-option DNS` sans domaine → un domaine de correspondance vide : les
  serveurs du VPN répondent pour tout, le temps du tunnel.
- À l'appel `down`, la clé est supprimée. Un profil avec `user nobody`
  exécute `down` sans les droits, et un `kill -9` ne l'exécute pas : à la
  montée, le script laisse donc un surveillant root qui retire la clé quand
  `openvpn` disparaît.
- Le script ne dépend de rien d'autre que des variables d'`openvpn` : `PATH`
  fixé, programmes appelés par leur chemin, chaque valeur poussée vérifiée
  (adresse, nom de domaine, nom d'interface) avant d'arriver à `scutil`.

Testé en shell, avec un `scutil` factice qui enregistre ce qu'on lui écrit.

### Cycle de vie

- **Utilisation.** Un VPN est utilisé tant qu'un terminal ouvert vise un
  serveur qui le référence. Les connexions secondaires (sonde, hooks,
  inspecteur) ne le maintiennent pas seules.
- **Coupure.** Quand le dernier terminal se ferme, Latch envoie
  `signal SIGTERM` par le socket — sans root, donc sans nouvelle fenêtre — après
  30 s de grâce : rouvrir aussitôt un terminal ne remonte pas le tunnel.
- **Seulement ce que Latch a monté.** Un tunnel adopté au lancement (voir
  ci-dessous) est traité comme monté par Latch.
- **Fermeture de Latch.** Les tunnels sont coupés. Une préférence pourra les
  garder ; pas en v1.
- **Plantage de Latch.** `openvpn` continue. Au lancement suivant, Latch
  trouve le socket dans `/var/run/app.latch.Latch/`, s'y reconnecte et adopte
  le tunnel.
- **Veille et réveil (§8).** `openvpn` se reconnecte seul : pas de fenêtre au
  réveil. `reconnectAll()` attend d'abord l'état `CONNECTED` des VPN concernés,
  puis relance les terminaux. Si le processus `openvpn` a disparu, Latch le
  remonte, avec une nouvelle fenêtre d'administration — l'utilisateur est
  présent, il vient d'ouvrir le Mac.

### Interface

- **Réglages → VPN** : liste, ajout par sélection d'un `.ovpn`, nom,
  identifiant, mot de passe (écrit au trousseau). L'import assainit
  immédiatement le profil et affiche les refus éventuels.
- **Serveur** : un sélecteur « VPN : aucun · Bureau · … ».
- **Barre latérale** : l'état du VPN à côté du serveur — monté, en cours,
  échec.
- **Bandeau du terminal** (§6) pendant la montée : « VPN Bureau : autorisation
  demandée… », « connexion… », puis l'échec s'il y en a un, cliquable vers le
  journal.
- **Défi d'authentification** (`static-challenge`, `CRV1`) : Latch affiche la
  question et transmet la réponse par le socket. Jamais stockée.

### Sécurité

- L'élévation est demandée par macOS, jamais par un mot de passe que Latch
  lirait ou injecterait (§6 interdit `sudo -S`).
- Le bundle signé et installé dans `/Applications` est protégé par macOS 13+
  contre la modification par d'autres apps ; la copie vérifiée par hash en
  root couvre l'intervalle entre vérification et exécution.
- Le socket de pilotage n'accepte que l'utilisateur de Latch
  (`--management-client-user`).

### Non-objectifs

- WireGuard, IPsec, OpenConnect, et tout autre protocole qu'OpenVPN.
- Détecter un tunnel monté par un autre client (Tunnelblick, OpenVPN Connect).
- Un coupe-circuit (« kill switch ») qui bloquerait le trafic hors du tunnel.
- Un démon privilégié, en v1.

### Tests

Écrits avant le code, comme pour le §3.3 :

- l'assainissement du `.ovpn` : directives refusées, fichiers intégrés,
  blocs inline, commentaires `#` et `;`, guillemets ;
- la construction de la commande root : échappement des chemins, du nom
  d'utilisateur, du délimiteur du heredoc s'il apparaît dans le profil ;
- l'analyse du protocole de pilotage : `>STATE:`, `>PASSWORD:`, `>LOG:`,
  `>HOLD:` ;
- le compte des utilisateurs d'un VPN et le délai de grâce ;
- le script DNS, avec un `scutil` factice.
