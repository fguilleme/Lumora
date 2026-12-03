# Réactivité des réglages — 3 décembre 2026

## Symptôme et constat

Salomé signale des réglages parfois saccadés et tardifs, éventuellement avec des masques ou de grandes images. Le phénomène exact sur son appareil n’a pas été profilé.

Deux causes sont identifiées dans le code :

- Chaque mouvement annulait la tâche précédente puis attendait 16 ms. Des événements arrivant plus vite que le calcul pouvaient empêcher tout aperçu de terminer pendant le geste. Même un rendu terminé était rejeté si une valeur plus récente existait.
- Le cache ne retenait qu’une table de couleur. La base et plusieurs masques différents s’évincaient mutuellement et imposaient de recalculer les mêmes tables à chaque aperçu.

## Correction

Un rendu se termine désormais pendant que seule la dernière demande suivante est retenue. Ses images peuvent être affichées pendant le geste. Au relâchement, seul l’état final exact peut remplacer la photo, en pleine qualité. Un nouveau geste peut annuler une ancienne demande de pleine qualité une seule fois ; les mouvements suivants ne s’annulent plus entre eux. Changer de photo ou invalider le contexte annule la tâche et vide la demande en attente.

Les tables sont identifiées uniquement par leurs paramètres de couleur. Le cache conserve jusqu’à 24 tables (12 MiB maximum), ce qui couvre la base et les 16 masques pris en charge. Les chemins photographiques existants, y compris les tables neutres des images IA, sont conservés.

Les graduations suivent la position continue du doigt. Les valeurs conservent leurs plages, pas, précision, sens et sensibilité ; le contrôle n’ajoute aucune inertie. Une manipulation reste une seule opération Undo.

## Vérification

| Vérification | Avant | Après |
| --- | --- | --- |
| Demandes pendant un calcul | Annulations répétées, résultats anciens rejetés | Un calcul actif et une dernière demande en attente |
| Table de couleur, base + 3 masques différents | 4 reconstructions par passage avec l’ancien cache à une entrée (déduit du code) | 0 reconstruction après échauffement, mesuré |
| Pixels du cache chaud / nouveau moteur | — | Identiques |

30 tests ciblés passent, dont :

- progression malgré 100 nouvelles demandes, regroupement des demandes intermédiaires ;
- abandon des anciens résultats après changement de contexte, reprise après erreur ;
- image de 6000 × 4000 pixels et trois masques : aperçu interactif limité à 960 pixels, réutilisation des quatre tables, pixels identiques au cache froid ;
- table de couleur identique pour les mêmes valeurs, maintien du rendu neutre des images IA ;
- régressions du dosage des préréglages, des masques, du rendu GPU et de l’export.

Mesure indicative sur le Mac de développement : environ 11 ms pour le passage chaud de la fixture 24 MP / trois masques. Ce nombre inclut le chemin de test natif ; il ne constitue pas une mesure de fluidité sur iPhone ni une comparaison chronométrée avec l’ancienne version.

Parcours UI sur le simulateur iPhone 18 Pro Max : premier contact sans saut, glissement relatif, un seul Annuler pour tout le geste, Rétablir exact, saisie numérique à 0,37 EV et reset. Le parcours du dosage des préréglages après réouverture passe également.

Résultats : `.build/PreviewResponsiveness-Gesture.xcresult` et `.build/PreviewResponsiveness-UI.xcresult` (le parcours des préréglages y passe ; le premier test de saisie avait une recherche de champ incorrecte, corrigée dans le test suivant). Tests natifs : `/tmp/lumora-preview-responsiveness-tests.log`.

## Limites

Pas encore de mesure ni de validation gestuelle de cette correction sur iPhone physique, ni avec le document exact de Salomé ou une chaîne Depth Lens/Éclairage lourde. Pas de modification des algorithmes, des réglages enregistrés, des presets ou des règles Undo/Redo. Pas de commit ni de push pour cette passe.
