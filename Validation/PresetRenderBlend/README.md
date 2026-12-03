# Dosage des préréglages — 3 décembre 2026

Le dosage mélange désormais les rendus terminés avant/après, dans l’espace d’affichage Display P3. Les paramètres du préréglage ne sont plus interpolés. Les hautes lumières écrêtées sont mélangées telles qu’elles apparaissent dans l’éditeur. Les rendus intermédiaires sont figés avant la réutilisation des textures GPU.

Le premier appui sur Appliquer enregistre le véritable point de départ. Un appui long ultérieur, Annuler/Rétablir et la réouverture de la photo conservent les mêmes extrémités et le même pourcentage. À 0 %, l’état de départ est restauré ; à 100 %, le préréglage complet. Le dosage intermédiaire reste non destructif et l’export recalcule les deux rendus à la résolution de travail choisie.

Si le préréglage contient un cadrage, ses deux rendus sont calculés dans le cadrage cible entre 1 et 100 % ; à 0 %, le cadrage de départ revient. L’aide et la note sous le dosage indiquent ce comportement.

## Validation

25 tests ciblés passent, ainsi que le parcours UI sur simulateur.

- Tests ciblés des pixels à 0/25/50/75/100 %, aller-retour entre pourcentages sans accumulation, hautes lumières écrêtées.
- Courbes, masque radial, émulation de film et rendu GPU de halo cinématique inclus dans le mélange.
- Aperçu, export PNG et inspection native, y compris une région décentrée.
- Persistance dans DocumentStore, restauration des extrémités, transaction Undo unique, boutons œil, cadrage et budget mémoire.
- Régressions existantes des préréglages, des effets créatifs, de la gomme et des budgets d’export.
- Parcours UI réussi dans la cible principale Lumora : création du preset, premier Appliquer, appui long, saisie de 50 %, Annuler/Rétablir, fermeture/réouverture de l’app, reprise à 50 % et saisie de 0 %. Simulateur iPhone 18 Pro Max, portrait, iOS 27.0.

Captures : [50 %](50-percent.png), [0 % après réouverture](0-percent-after-relaunch.png).

Résultats UI : `.build/PresetBlend-UI-Final.xcresult`.
Tests Swift : `/tmp/lumora-preset-blend-tests.log` (paquet temporaire macOS 15 utilisant les sources du checkout principal ; les anciennes suites complètes comportent des erreurs de compilation préexistantes).

## Limites

Compilation signée installée et lancée sur l’iPhone 15 Pro physique (ZAPHODICUS) le 3 décembre 2026 ; processus Lumora confirmé actif. Les gestes de dosage restent à valider manuellement sur cet appareil. Pas de nouveau test avec un RAW réel ou avec les modèles Depth Lens/Éclairage ; le test RAW conditionnel des budgets mémoire n’a pas reçu de fixture. Les rendus ordinaires à 0/100 % continuent d’utiliser le chemin existant. Les mélanges successifs sont bornés à 16 rendus pour éviter une croissance excessive ; l’application complète d’un preset reste disponible au-delà de cette limite.

La version, les métadonnées de publication et les autres modifications locales préexistantes sont conservées. Le test manuel du dosage sur l’iPhone sera effectué par Salomé.
