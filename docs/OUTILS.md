# Fiches des outils

Une fiche par outil de la barre. Méthode : écrire, tester, mesurer, puis passer au suivant.

Les mesures viennent du banc d'essai `ToolPerformanceBenchmarks` :
- toile 8K (8192 × 4096), 30 calques en modes variés, parsemés de détails ;
- calque peint au milieu de la pile (calque 16) ;
- une image après chaque événement du Pencil (3 tampons par événement, 80 événements), comme dans l'app ;
- lignes « PERF outil … » de l'étape « Banc d'essai de performance » (Release) de la CI.

**À lire avec prudence.** Le GPU de la CI est virtualisé, lent, et la machine change d'un passage à l'autre (jusqu'à
3 fois plus lente). Les chiffres servent à comparer avant et après sur une même machine, pas à promettre un temps sur
l'iPad. Les vraies mesures (latence du Pencil, images par seconde, mémoire) se font sur l'iPad Air 5.

- **Avant** : banc d'essai du 2026-12-30 au matin (commit ff1b3e7).
- **Après** : boucle 4 (commit 2d38fa3), sauf mention contraire. Le premier trait et la fin du trait viennent de la
  boucle 7 (commit c873657), passée sur une machine environ 1,6 fois plus lente : même là, ils sont plus rapides.
- Une image tient en 33 ms pour 30 images par seconde, en 8 ms pour 120.

## Résumé

| Outil | Mesure principale (CI, 8K, 30 calques) | Avant | Après |
|---|---|---|---|
| Pinceau (rond, aquarelle, huile) | image moyenne pendant le trait | 2,2 à 2,4 ms | 1,8 à 2,2 ms |
| Pinceau | annuler un trait | 17 à 18 ms | 4 à 5 ms |
| Pinceau rond | première image du premier trait / fin du trait | 632 / 52 ms | 15 / 9,7 ms (boucle 7) |
| Pinceau aquarelle | première image / fin du trait | 667 / 29,5 ms | 21,9 / 22,5 ms (boucle 7) |
| Gomme | image moyenne / annuler | 2,5 / 21,5 ms | 2,7 / 11,0 ms |
| Doigt | image moyenne / annuler | 3,3 / 20,5 ms | 3,0 / 10,8 ms |
| Clonage | début du trait / image moyenne | 165 / 27,4 ms | 3 / 12,2 ms |
| Pinceau d'effet | préparation / image moyenne | 2 469 / 24,2 ms | 1 091 / 7,9 ms |
| Déformer | image moyenne | 22,0 ms | 10,0 ms |
| Remplissage | calcul / image suivante | 4 492 / 1 077 ms | 351 / 34 ms |
| Dégradé | calcul / image suivante | 2 095 / 594 ms | 855 / 5 ms |
| Sélection | lasso fermé / pinceau dans la sélection | 154 / 17,1 ms | 25 / 6,9 ms |
| Sélection automatique | zone, masque et image | 1 275 ms (boucle 1) | 474 ms |

## Pinceau

**Chemin.** Sur le GPU (`BrushEngine`) : masque du trait, aquarelle (lavis mouillé), peinture épaisse (huile,
acrylique). Les tuiles du trait sont relues dans le calque au lever du Pencil, puis compressées en arrière-plan.

**Tests.** `BrushEngineTests` (GPU contre la référence CPU), `StrokeMaskGPUTests`, `MediumGPUTests`,
`PaintDynamicsGPUTests`, `BrushTipGPUTests`, `StrokeReplayTests`, `StackCanvasTests` (trait validé, abandonné, annulé ;
verrou alpha). Essai dans le simulateur : un trait avec chaque pinceau.

| Mesure | Avant | Après |
|---|---|---|
| Image moyenne (rond / aquarelle / huile) | 2,4 / 2,2 / 2,3 ms | 2,2 / 2,1 / 1,8 ms |
| Pire image après la première (rond) | 4,6 ms | 3,1 ms |
| Première image du premier trait (rond) | 632 ms | 15 ms (boucle 7) |
| Première image (aquarelle, juste après) | 667 ms | 21,9 ms (boucle 7 ; 582 ms en boucle 6, couleur pas encore préparée) |
| Fin du trait, fil principal (rond / aquarelle / huile) | 52 / 29,5 / 30,7 ms | 9,7 / 22,5 / 24,1 ms (boucle 7) |
| — dont relecture des tuiles (rond) | — | 23 ms (boucle 5) → 2,1 ms (boucle 7) |
| Préparation d'avance (toile au repos) | — | 95 images, pire 293 ms sur la CI (16 tuiles par image) |
| Annuler (rond, image comprise) | 18,3 ms | 5,1 ms |

**Ce qui a changé.** Tuiles d'une couleur envoyées au GPU d'un pixel ; annuler copie les tuiles depuis le cache du GPU ;
masque, original et couleur du trait préparés d'avance, 16 tuiles par image, quand la toile est au repos (la couleur
depuis la boucle 7) ; fin du trait relue par le GPU (boucle 6).

**Pas vérifié.** La latence réelle du Pencil sur l'iPad. La préparation d'avance sur l'iPad : elle prend la mémoire
que le premier trait aurait prise (768 Mo à 8K), seulement plus tôt. Préparer aussi les copies de l'anticipation
(1,3 Go en tout) faisait manquer de mémoire la machine de la CI (7 Go) : elles restent créées au besoin. La pire image
de la préparation (293 ms sur la CI, la première, qui crée les textures) : à mesurer sur l'iPad.

**Reste.** Mesurer la première image du premier trait sur l'iPad ; si elle reste lente, chercher ce que le GPU met en
place au premier dab.

## Gomme

**Chemin.** Le même que le pinceau (GPU), en mode effacer.

**Tests.** Ceux du pinceau (le mode effacer passe par les mêmes kernels, comparés au CPU).

| Mesure | Avant | Après |
|---|---|---|
| Image moyenne | 2,5 ms | 2,7 ms |
| Fin du trait (fil principal) | 25,8 ms | 13,8 ms (boucle 7) |
| Compression en arrière-plan | 65,5 ms | 45,4 ms |
| Annuler | 21,5 ms | 11,0 ms |

**Pas vérifié.** Sur l'iPad.

**Reste.** Rien de lent sur la CI.

## Doigt

**Chemin.** Sur le GPU (kernel `smudgeDab`, référence CPU `TiledLayer.smudge`). Hors chemin GPU (sélection, masque),
la référence CPU prend le relais.

**Tests.** `StackCanvasTests.testGPUSmudgeMatchesCPU` (avec et sans flou), `testSmudgeStaysOnFastPath`,
`SpatialToolTests` (le doigt étire la couleur, garde la couverture, floute).

| Mesure | Avant | Après |
|---|---|---|
| Image moyenne | 3,3 ms | 3,0 ms |
| Fin du trait | 21,5 ms | 5,9 ms (boucle 7) |
| Annuler | 20,5 ms | 10,8 ms |

**Pas vérifié.** Sur l'iPad.

**Reste.** Rien de lent sur la CI.

## Clonage

**Chemin.** Sur le calque CPU : tous les dabs d'un événement sont posés sur une copie décodée des tuiles, chaque tuile
réencodée une fois ; tuiles envoyées à l'affichage par le GPU depuis son cache. L'instantané de la source est une copie
du calque sans recompression.

**Tests.** `BatchTransferTests` (lot contre dabs un à un ; enregistré, annulé au bit près),
`SpatialToolTests.testCloneCopiesThroughRotation`.

| Mesure | Avant | Après |
|---|---|---|
| Début du trait (instantané) | 165 ms | 3 ms |
| Image moyenne | 27,4 ms | 12,2 ms |
| Pire image | 79,6 ms | 47,7 ms |
| GPU par image | ≈ 16 ms | 3,7 ms |
| Annuler | 21,8 ms | 7,5 ms |

**Pas vérifié.** La pire image (48 ms) dépasse encore 33 ms : un événement qui entre dans de nouvelles tuiles les décode
toutes. Pas mesuré sur l'iPad.

**Reste.** Un kernel GPU pour le clonage, comme pour le doigt (le trait resterait sur le GPU).

## Pinceau d'effet

**Chemin.** Au choix de l'effet, le calque est copié sur le GPU (de GPU à GPU depuis la texture du calque actif), flouté
en entier, relu dans un calque de travail sans historique. Le trait recopie ensuite ce calque sous le pinceau (chemin
du clonage).

**Tests.** `FilterEngineTests` (GPU contre CPU ; aperçu en direct appliqué et abandonné dans la toile, texture identique
au calque), `FilterReferenceTests`.

| Mesure | Avant | Après |
|---|---|---|
| Préparation (copie, flou, relecture) | 2 469 ms | 1 091 ms |
| — copie du calque vers le GPU | — | 316 ms |
| — flou de tout le calque | — | 606 ms |
| — relecture | — | 146 ms |
| Image moyenne | 24,2 ms | 7,9 ms |
| Pire image | 32,0 ms | 12,1 ms |

**Pas vérifié.** Une seconde de préparation sur la CI : sur l'iPad le GPU est bien plus rapide (pas mesuré).

**Reste.** Ne flouter que les tuiles peintes, ou flouter sous le pinceau à la demande.

## Déformer

**Chemin.** Comme le clonage : calque CPU, tous les dabs d'un événement sur une copie décodée des tuiles (pousser,
tourbillon, pincer, gonfler), envoi à l'affichage par le GPU.

**Tests.** `BatchTransferTests` (pousser, tourbillon, pincer : lot contre dabs un à un), `DeformationToolTests`.

| Mesure | Avant | Après |
|---|---|---|
| Image moyenne | 22,0 ms | 10,0 ms |
| Pire image | 24,3 ms | 52,9 ms |
| GPU par image | ≈ 16 ms | 3,0 ms |
| Annuler | 18,8 ms | 4,7 ms |

**Pas vérifié.** La pire image a augmenté sur ce passage (une seule image ; à revoir sur d'autres passages et sur
l'iPad).

**Reste.** Un kernel GPU pour déformer.

## Remplissage

**Chemin.** Zone décidée tuile par tuile en parallèle (une tuile vide ou d'une couleur d'un coup), puis par travées ;
couleur posée tuile par tuile en parallèle (tuiles d'une couleur gardées d'une couleur) ; envoi à l'affichage par le
GPU (une tuile d'une couleur en un pixel). Limité à la sélection.

**Tests.** `FloodFillReferenceTests` (même zone et mêmes pixels que le remplissage pixel par pixel ; tuiles vides et
d'une couleur), `SpatialToolTests` (anneau, couture et pôle, seuil), `GradientGPUTests` (limite de la sélection).

| Mesure | Avant | Après |
|---|---|---|
| Calcul (fil principal) | 4 492 ms | 351 ms |
| — zone seule | — | 215 ms |
| Image suivante | 1 077 ms | 34 ms |
| Annuler | 79,3 ms | 32,1 ms |

**Pas vérifié.** Sur l'iPad (8 cœurs au lieu de 3 sur la CI : la partie parallèle devrait aller plus vite).

**Reste.** Calculer la zone sur le GPU.

## Dégradé

**Chemin.** Sur le GPU (kernel `sphereGradient`, référence CPU `TiledLayer.applyGradient`) : copie de départ de GPU à
GPU, dégradé, relecture dans le calque, puis résultat recopié dans la texture du calque actif par le GPU. Limité à la
sélection.

**Tests.** `GradientGPUTests` (GPU contre CPU, linéaire et radial, deux espaces ; dans la toile : texture identique au
calque, annulé au bit près, limité à la sélection), `SpatialToolTests.testGradientFillsTheLayer`.

| Mesure | Avant | Après |
|---|---|---|
| Calcul (fil principal) | 2 095 ms | 855 ms |
| Image suivante | 594 ms | 5 ms |
| Annuler | 76,0 ms | 30,5 ms |

**Pas vérifié.** Sur l'iPad.

**Reste.** Ne relire que les tuiles qui changent ; aperçu en direct pendant le glisser.

## Sélection

**Chemin.** Masque de sélection en tuiles (`SelectionMask`), combiné en parallèle ; envoi à l'affichage avec les tuiles
d'une couleur posées d'un coup. Sélection automatique : même zone que le remplissage.

**Tests.** `SelectionMaskTests` (formes et combinaisons, lasso autour de toute la pièce sans coupure, contour adouci,
sélection automatique, toute opération limitée), `SelectionDisplayTests`, `SphericalLassoTests`.

| Mesure | Avant | Après |
|---|---|---|
| Lasso fermé (masque et image) | 154 ms | 25 ms |
| Sélection automatique (zone, masque et image) | 1 275 ms (boucle 1) | 474 ms |
| — envoi à l'affichage | 463 ms (boucles 2 et 3) | 30 ms |
| Pinceau dans la sélection : image moyenne | 17,1 ms | 6,9 ms |
| Pinceau dans la sélection : pire image | 46,9 ms | 26,1 ms |

**Pas vérifié.** Sur l'iPad.

**Reste.** Le masque de la sélection automatique (160 à 200 ms) : le combiner sur le GPU.
