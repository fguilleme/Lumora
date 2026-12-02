# Onglet IA — validation du 2 décembre 2026

Intégré dans `/Volumes/XTRA/Dev/Lumora`, branche `main`, projet/schéma Lumora, bundle `com.guilleme.Lumora`. Les changements et artefacts préexistants sont conservés. Aucun changement de renderer, de preset ou de schéma photographique.

## Fonctionnement

- Consigne libre, sans ajout caché au texte, enregistrable sous un nom et réutilisable depuis le bouton livre. Suppression par balayage ; conservation après relancement.
- Réglages > Connexions IA : OpenAI avec accès direct à sa page de clés ; fal.ai avec accès direct à sa page de clés et FLUX.3 Image Edit par défaut ; serveur personnalisé avec URL complète et modèle facultatif.
- Clés personnelles séparées par fournisseur, dans le trousseau, accessibles appareil déverrouillé, sans synchronisation iCloud. Aucune clé de développeur embarquée. Aucun appel réseau IA à l'ouverture des réglages.
- Générer prépare le rendu actuel à 2048 px maximum, JPEG sRGB. Les blocs EXIF/XMP/IPTC et commentaires sont retirés sans modifier les données JPEG compressées ; le profil couleur est conservé.
- GPT Image utilise `/v1/images/edits` en JSON. fal.ai utilise la file d'attente et ses URL de suivi vérifiées ; annulation distante tentée en cas d'interruption. Aucun renvoi automatique d'une demande payante par Lumora.
- Serveur personnalisé : protocole OpenAI image edits en multipart (`image`, `prompt`, `n`, `response_format=b64_json`, `model` facultatif), réponse `data[0].b64_json`. Les protocoles natifs ComfyUI/Automatic1111 nécessitent une passerelle compatible. L'URL locale désigne un serveur sur le réseau, pas un modèle exécuté sur l'iPhone. HTTPS requis hors réseau local ; aucune désactivation TLS.
- Comparaison Avant/Résultat IA, puis enregistrement explicite comme nouvelle photo de la bibliothèque. L'original et son historique restent disponibles. La résolution du résultat dépend du fournisseur. Annuler peut ne pas arrêter une demande déjà en cours chez le fournisseur.

## Résultats

- Compilation de la cible principale sur simulateur : réussie, Swift 6.
- 9 tests de contrats réseau : réussis. Requêtes GPT/fal/personnalisées, séparation des en-têtes, validation des URL, erreurs sans données sensibles, absence de renvoi après quota, suivi et annulation de la file fal, retrait des métadonnées sans modification du JPEG.
- 3 tests UI sur iPhone 18 Pro Max / iOS 27, compilation signée : réussis (`.build/AI-UI-Final.xcresult`).
  - Choix des fournisseurs, liens des pages de clés, consignes enregistrées/réutilisées/supprimées et conservées après relancement.
  - Envoi au serveur de test local, comparaison avant/après, sauvegarde comme nouvelle photo.
  - Enregistrement d'une clé factice dans le trousseau, lecture après relancement, suppression. La clé factice est supprimée en fin de test.
- Le serveur local a reçu la consigne attendue, un JPEG 2048 × 1394, sans bloc EXIF et sans en-tête d'authentification lorsque la clé était absente.
- Deux avertissements de géométrie SwiftUI « Invalid frame dimension » sont émis lors de l'apparition du clavier dans l'éditeur existant. Ils ne font pas échouer les tests et aucun contrôle bloqué n'a été constaté dans les parcours testés.

## Limites

Aucun appel payant réel à OpenAI ou fal.ai : qualité photographique, accès des comptes, crédits et latence réelle non validés. Le serveur local de test renvoie une fixture PNG fixe, ce n'est pas une génération IA. Aucun test sur iPhone physique, iPad, paysage ou taille de texte d'accessibilité dans cette passe.

Le lancement de la suite SwiftPM complète reste bloqué par l'usage préexistant de `MTLCompileOptions.mathMode` sans garde macOS 15 dans DepthLensRenderer (package déclaré macOS 14). Les 9 tests réseau sont isolés avec les mêmes fichiers source et tests : `sh Validation/AI/run_client_tests.sh`. Le code Depth Lens n'a pas été modifié.

Les tests UI du trousseau doivent utiliser une compilation signée (`CODE_SIGNING_ALLOWED=YES`). Une compilation simulateur non signée n'a pas accès au trousseau et affiche une erreur explicite ; aucun contournement ni stockage en clair n'est utilisé.

Pour le test UI local, démarrer `python3 Validation/AI/mock_image_server.py CHEMIN_FIXTURE_PNG` avant `testCustomServerPreviewAndSaveCopy`. Le serveur écoute uniquement sur 127.0.0.1:8765 et ne contacte aucun service externe.

## Documentation consultée

- [OpenAI : image edits](https://developers.openai.com/api/reference/resources/images/methods/edit)
- [fal.ai : FLUX.3 Image Edit](https://fal.ai/models/blackforestlabs/flux-3/edit-image/api)
- [fal.ai : queue API](https://fal.ai/docs/documentation/model-apis/inference/queue)
- [Apple : NSAllowsLocalNetworking](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking)

## Correction du clavier portrait

Après le retour appareil du 2 décembre : la hauteur réduite par le clavier était prise pour un passage en paysage. L'éditeur lit désormais les dimensions de sa fenêtre, indépendamment du clavier. Les commandes IA conservent leurs tailles naturelles et passent sur deux rangées si nécessaire. Le bouton Générer utilise un rectangle arrondi et un libellé sur une ligne.

Deux tests supplémentaires passent (`.build/AI-Keyboard-Fix3.xcresult`) : portrait avec clavier, fermeture du clavier, libellés et boutons non superposés ; positions des contrôles gauche/droite en paysage. Capture portrait vérifiée visuellement : `keyboard-fixed-fr.png`. L'avertissement SwiftUI de dimension non finie pendant l'apparition du clavier est encore émis ; aucune commande bloquée dans ce parcours. Les captures XCTest paysage sont incorrectement cadrées pendant la rotation du simulateur ; les assertions de position passent, mais ces captures ne sont pas livrées comme preuve visuelle du paysage.

## Choix de la destination du résultat IA

L'écran de résultat propose « Nouvelle image » (choix initial) et « Photo actuelle ». La seconde option conserve l'identifiant, le nom, les favoris et le classement du document. Le résultat complet devenant la nouvelle base, les réglages déjà envoyés sont intégrés aux pixels ; les réglages de développement repartent à leurs valeurs neutres. Une seule opération Annuler retrouve l'image et tous les réglages précédents ; Rétablir réapplique la modification. Le geste de comparaison conserve l'original importé.

La variante est copiée dans `AIImages/<UUID>.png` à l'intérieur du document, référencée par l'état d'édition. Le fichier original n'est jamais remplacé. Les références ne sont pas incluses dans les presets. Les variantes sont conservées jusqu'à la suppression du document, afin que l'historique puisse les retrouver. Une demande devenue obsolète après un changement de photo/réglages ne peut pas écraser le travail courant.

Validation complémentaire : 12 tests ciblés passent (9 contrats réseau et 3 tests de révision : octets de l'original intacts, même identifiant et même nombre de documents, persistance, export, Annuler/Rétablir, presets portables, ancien JSON et document supprimé). Exécutés avec le moteur natif SwiftPM dans un manifeste temporaire macOS 15 et un groupe de tests ciblé ; les anciens tests Depth Lighting/Highlight Recovery ne compilent pas avec leurs initialisateurs actuels et ne sont pas modifiés dans cette tâche.

Les deux parcours UI passent sur simulateur signé avec le serveur local factice : nouvelle image (`.build/AI-ResultChoice-UI2.xcresult`) ; modification de la photo, Annuler/Rétablir et restauration après relancement (`.build/AI-ResultChoice-Undo.xcresult`). Les requêtes payantes réelles ne sont pas répétées. Capture `result-destination-test.png` : la zone verte est une fixture de test, pas une génération IA réelle.

Validation UI finale après séparation de l'image de comparaison et de la base utilisée pour la géométrie : `.build/AI-ResultChoice-Final.xcresult`, succès. La géométrie, les masques, la pipette et la correction continuent de calculer leurs coordonnées sur le raster actif ; la comparaison visuelle utilise séparément l'original importé. Le renderer photographique n'a pas été modifié.
