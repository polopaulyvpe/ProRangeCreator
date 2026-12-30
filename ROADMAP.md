# Feuille de route

| Phase | Contenu | État |
|---|---|---|
| 0 | Cadrage, squelette, CI, docs (D1, D7, D8) | ✅ fait, CI verte |
| 1 | Spike : projection et pinceau sphérique (CPU), mesure mémoire 16K | 🟡 15 tests verts sur CI, mesures sur l’iPad en attente |
| 1 | Fondations : tuiles éparses, format de projet, journal, déversement disque, budget mémoire (D2, D3) | ✅ CI verte ; mesures mémoire sur l'iPad en attente (installation bloquée côté Apple) |
| 2 | Visualisation : sphère, dépliage, fenêtre plane, LOD, tone mapping (D5, D12) | 🟡 code et tests poussés ; reste à valider sur l'iPad (fluidité, gestes). Limite : affichage plafonné à 8K, pas encore de texture virtuelle pour le détail 16K. EDR non applicable (écran SDR) |
| 3 | Cœur de peinture Metal, latence du stylet, gomme, couleur, annulation (D4, D6) | 🟡 code et 56 tests verts (GPU contre CPU sur le runner) ; reste à mesurer sur l’iPad la latence du trait (cible ≤ 16 ms) et à valider la sensation ; anticipation par touches prédites faite (2026-11-02) |
| — | **MVP** = phases 0 à 3 + export EXR/HDR simple | 🟡 code complet, 66 tests verts (relecture ImageIO comprise) ; reste la validation sur l’iPad (installation bloquée côté Apple) |
| 4 | Calques, modes de fusion, masques, budget mémoire | 🟡 pile 50 calques, 26 modes, masques, groupes, écrêtage, verrou alpha, fusion, aplatissement, projet v2 ; shader contre CPU testé pour les 26 modes ; reste la validation sur l’iPad (fluidité du chemin CPU, mémoire des 3 textures) |
| 5 | Outils sphériques | 🟡 lots A, B et C faits ; manquent la déformation par grille, les ellipses et polygones QuickShape, le texte modifiable ; reste la validation sur l’iPad |
| 5 bis | Dessin 360 : perspective à points de fuite, peinture sur un plan, rotation d'un calque, regards et demi-tour | 🟡 code et tests poussés ; reste la validation sur l'iPad (poignées, sensation du trait calé, fluidité de la grille) |
| 9 bis | Reprises de ProCraft : bords humides, lissage du tracé, imports Photoshop / GIMP / Krita, doigt, glisser la couleur, frotté à 3 doigts, fenêtre de référence, export PSD | 🟡 code et tests poussés ; reste la validation sur l'iPad |
| 6 | Ajustements et filtres | 🟡 fait (5 ajustements, 6 filtres, aperçu en direct, pinceau d’effet) ; manquent trame, glitch, flou de perspective, l’aperçu en direct sur le chemin CPU ; reste la validation sur l’iPad |
| 7 | Import/export complet, import de pinceaux (D9, D10) | 🟡 lot A (PNG, JPG, TIFF, orientation, cubemap, lot de résolutions) et lot B (import 3 modes, Photos, presse-papiers, glisser-déposer) faits ; lot C (forme et grain du pinceau, import .brush/.brushset et PNG, bibliothèque .prbrush, timelapse H.265) fait ; PIZ non écrit ; clés Procreate à vérifier sur de vrais pinceaux ; reste la validation sur l'iPad |
| 8 | HDR et lumière (D11) | 🟡 reprise le 2026-12-10 (HDRI pour la 3D) : intensité EV et température de couleur, calques de lumière (soleil, disque, softbox, ciel physique), aperçu d'éclairage (sphères), histogramme, sonde, zébrures ; reste la validation sur l'iPad |
| 9 | Bibliothèque, galerie, préférences, finitions | 🟡 galerie à vignettes, sauvegarde automatique et réouverture, instantanés, préférences (thème, gaucher, pression, gestes, défauts), interface masquable, 16 pinceaux et tampons intégrés faits ; sans ciels physiques ni studios (choix) ; passe de performance impossible sans l'iPad ; reste la validation sur l'iPad |
| 10 | Animation : ligne de temps, image par image (cellules, pelures d'oignon), clés d'opacité, de visibilité, de rotation et de lumière avec courbes, effets de lumière (scintillement, pulsation, clignotement), cycle jour / nuit à la position réelle du soleil, boucles, export en séquence EXR / HDR / PNG et en vidéo 360 | 🟡 code et tests écrits le 2026-12-10 ; reste la validation sur l'iPad (fluidité de la lecture en 8K, mémoire des lumières animées) |
| 11 | Zéro ralentissement : mesures dans l'app (cadence, CPU, GPU, saccades, latence, rapport JSON), 60 Hz réguliers si 120 Hz ne tient pas pendant un geste, enregistrement incrémental | 🟡 code écrit le 2026-12-10 ; reste : rapports de Paul sur l'iPad, puis lumières sur le GPU, pipelines compilés en arrière-plan, masques et sélection sur le GPU selon les mesures |
| 12 | Ce qui manquait face à la concurrence : lumières de studio (anneau, bande, dégradé, caches noirs), extraction du soleil d'un HDRI, placement d'une lumière par son reflet, aperçu sur un modèle 3D, regard au gyroscope, fusion HDR de photos, inclinaison et roulis animés, trajet de caméra et vidéo plate 16:9, exposition animée, exemples et visite de bienvenue, interface en anglais | 🟡 code et tests écrits le 2026-12-10 ; restent la validation sur l'iPad et, plus tard : déformation par grille, texte modifiable, EXR PIZ, iCloud, visionOS |
| 20 | Demande de Paul du 2026-12-30 : scanner sans quitter la toile | 🟡 code écrit : bouton Scanner dans la barre du haut, scan posé sur un nouveau calque, toile non redessinée et cache GPU rendu pendant le scan ; reste l'essai sur l'iPad |
| 19 | Demande de Paul du 2026-12-24 : 30 calques en 30 modes sur une toile parsemée de détails, 30 images/s au moins | 🟡 code et tests écrits : composition en une passe par tuile, changer de calque ne recompose rien, seules les tuiles touchées par un changement de la pile, sélection sur le chemin GPU, cache de tuiles adaptatif, vignettes et enregistrement par tuile ; reste la mesure sur l'iPad (Préférences > Mesures de performances, toile 8K de 30 calques) |
| 18 | Retours de Paul du 2026-12-19 au 2026-12-23 : pinceaux jamais flous ni pixelisés ; scan (3 600 points effacés au geste, voile flou si trop vite, exposition automatique, objets proches gardés si la profondeur le confirme) ; lasso rempli sur la sphère et annulation pendant le tracé ; crayons au toucher de mine ; .hdr, .hdri, .dds et .pfm convertis en PNG à l'import ; cubemaps d'Unreal Engine (alpha ignoré, Z en haut) | 🟡 code et tests poussés (`d84f57e`) ; reste la validation sur l'iPad |
| 17 | Vrais médiums (demande de Paul du 2026-12-18, 4 vidéos de référence) : aquarelle mouillé sur mouillé, auréoles, coulures, mélange pigmentaire ; huile et acrylique à poils, épaisseur, mélange au frais, toile ; graphite 2H à 8B sur le grain du papier | 🟡 code et tests écrits ; reste la validation sur l'iPad (rendu face aux références, fluidité avec la carte d'humidité) |
| 16 | Retours de Paul du 2026-12-18 : scan qui suit le geste sans pencher l'iPad à une hauteur précise, trous et bords d'objets, vignettes de la galerie | 🟡 code et tests écrits ; reste la validation sur l'iPad |
| 15 | Retours de Paul du 2026-12-17 : arrêt de l'app au premier trait, scan avec objets et personnes proches (profondeur par photo) | 🟡 code et tests écrits ; reste la validation sur l'iPad |
| 14 | Retours de Paul du 2026-12-16 : latence du Pencil, bibliothèque courte, aquarelle calculée, import DDS / HDR / PFM, scan par balayage, galerie nette et exemples peints | 🟡 code et tests écrits ; reste la validation sur l'iPad (latence, rendu de l'aquarelle, raccords du scan) |
| 13 | Scan de l'environnement avec la caméra (ARKit), assemblé en HDRI et posé sur la toile | 🟡 code et tests écrits le 2026-12-13 ; reste la validation sur l'iPad (raccords, lumières, mémoire en 8K) |

## Démo du spike (à faire par Paul sur l'iPad)

1. Onglet **Pinceau** :
   - Toucher **Grille de test**. Les tampons s'étirent à plat vers les pôles : c'est voulu, ils sont ronds sur la sphère. Ceux de la couture (bords gauche et droit) se raccordent sans coupure.
   - Peindre en travers de la couture et autour du haut de l'image.
   - Activer **Empreinte écran** pour comparer avec un pinceau naïf, qui serait déformé sur la sphère.
2. Onglet **Mémoire** :
   - Noter la mémoire disponible.
   - Ajouter des calques 16K RGBA16F jusqu'à l'échec ou la fermeture de l'app, et noter la dernière ligne.
   - Recommencer en 8K.
