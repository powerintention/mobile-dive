# M4 · banc Swift 6 hors ligne

Depuis la racine, lancer `swiftc -swift-version 6 -O M4/Trajectory.swift M4/main.swift -o /tmp/m4 && /tmp/m4`.

Prototype autonome hors de la cible iOS. Il ne capture rien et n’injecte aucun geste. Le banc utilise des états synthétiques. Le journal de 50 essais se limite à l’application, deux états initiaux, l’intention, le verdict et la date. La dernière tentative correspondante fait foi pendant 24 h. Une erreur de stockage doit suspendre le rejeu.

Pour l’intégration, fournir des états fiables du même lecteur et de la même fenêtre. En cas de doute sur la cible ou sur une interruption tactile, refuser. Les coordonnées retournées sont des fractions d’écran pour PhoneMove.tap à recalculer au dernier instant après validation des permissions. Un changement de surface impose une nouvelle observation complète. Le delta énumère les champs à relire. Le verdict constate une transition compatible, sans prouver sa cause. Aucun apprentissage de texte libre. Les limites de 350 ms, 3 s et 24 h sont expérimentales. ReplayChain orchestre de 1 à 5 gestes connus en mémoire. L’appelant fournit la séquence et valide chaque effet. Une interruption avant l’envoi appelle stop(), après l’envoi elle se signale par check(interrupted: true). La découverte automatique de séquences reste hors périmètre.
