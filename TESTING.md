# Tests

## Où ça tourne

Tout tourne sur **GitHub Actions** (`.github/workflows/build.yml`), à chaque push sur `main` :

1. `swift test --parallel` dans `Packages/ProRangeKit` (macOS) ;
2. génération du projet avec XcodeGen, compilation iPadOS non signée, puis publication du `.ipa` comme artefact (gardé 14 jours).

```bash
gh run watch
gh run view --log-failed
```

## Suites actuelles (PRCore)

| Suite | Vérifie |
|---|---|
| `ProjectionTests` | Directions connues ; aller-retour pixel ↔ direction (pôles, couture, coins) ; aller-retour lat/lon ; plan tangent équidistant ; nord local ; espacement des dabs sur la sphère ; courbe sRGB |
| `SphericalBrushTests` | Empreinte bornée = parcours complet ; aire = calotte à 1,5 % près ; rondeur dans 16 secteurs à un texel près ; dureté |
| `MemoryBudgetTests` | Tailles des calques pleins (2K à 16K) ; calques garantis pour 5 Gio disponibles |

| `BlendModeTests` | Valeurs connues des modes séparables ; comportement > 1 (bornés / non bornés) ; règles de luminosité des modes non séparables ; codes identiques au shader ; composition (Procreate, transparent, opacité nulle) ; Normal = pinceau ; verrou alpha |
| `SphereToolsTests` | Symétries (nombre de copies, reflets, latitude conservée en radiale, axe qui suit la vue) ; paramètre des dégradés linéaire et radial ; rotation minimale entre deux directions |
| `SelectionShapeTests` | Rectangle, ellipse, polygone ; modes de combinaison ; projection inverse exacte (rectiligne, fenêtre plane, dépliée près de la couture), rien derrière la caméra ; transformation sphérique (origine → cible, inverse, échelle angulaire) |
| `DeformationTests` | Gnomonique aller-retour ; homographie par quatre coins (coins, inverse, identité, cas dégénéré) ; distorsion (identité, décalage, hémisphère opposé) ; QuickShape (ligne tremblée, cercle, gribouillis refusé) |
| `PaintingTests` | Courbe prolongée au-delà de 1 (continuité, réversibilité) ; gris moyen façon Procreate ; fusions d'accord sur fond vide et opaque ; gomme ; dynamique de pression ; HSB et hexadécimal |
| `AdjustmentTests` | Courbe identité, monotone, passant par ses points, prolongée en HDR ; ajustements neutres, désaturation, inversion, dégradé, recoloration (hors tolérance intacte), teinte HDR, balance ; bruit sphérique déterministe, continu sur la couture, uniforme |
| `BrushTipTests` | Échantillonnage bilinéaire (centres de texels, répétition) ; forme sur la sphère (côtés, coins du carré, hors carré), demi-tour ; grain (profondeur, continuité sur la couture) ; réglages → pointe et angle du trait |
| `PreferencesTests` | Aller-retour JSON ; champ inconnu, manquant ou illisible sans perte des autres ; courbe de pression (linéaire, ferme, douce, bornes) |
| `BuiltInBrushesTests` | Catalogue complet (catégories, identifiants uniques), textures ni vides ni pleines et dans [0, 1] ; tampon soleil (cœur, halo) et silhouette de collines (pleine en bas, vide en haut) sur la sphère |
| `ViewStateTests` | Direction regardée selon yaw et tangage ; bords du champ ; vue dépliée = équirectangulaire ; hors panorama ; extrémités du morphing ; dépliage et repliage centrés ; six faces ; bornes et sens des gestes |
| `StrokeStabilizerTests` | Sans réglage : inchangé ; chaque réglage efface le tremblement et finit sur la mine ; StreamLine en retard puis rejoint la main ; même lissage à 240 et 120 Hz ; un toucher reste en place ; pression lissée ; filtre du mouvement symétrique, de somme 1, qui coupe les tremblements ; vitesse mesurée à l'écran |
| `Drawing360Tests` | Trait calé sur le grand cercle du point de fuite, choix de l'axe selon le geste, départ sur le point de fuite ; repère rigide orthogonal, verticales fixes, points libres ; ellipse d'un tampon sur un plan contre la géométrie réelle du sol, ellipse rendue, ellipse très fine, ligne de fuite, espacement ; regards (plus court chemin, capture dans les trois vues, faces opposées) |
| `ScreenShapeTests` | Forme parfaite : ligne tremblée → droite, rond → cercle, ovale → ellipse (axes et angle), carré, triangle, ligne brisée ; gribouillis et courbe restent à main levée ; réglage (ligne qui suit, calée à 15° ; ellipse agrandie, tournée, rendue ronde) ; contour fermé et régulier |
| `PaintDynamicsTests` | Couleur par texel du masque (texel vierge exact, glacis plein recouvert selon la force du tampon) ; dynamique de couleur (neutre, couleur secondaire par la pression, assombrir, demi-tour de teinte) ; mélange humide (sans dilution rien ne se passe ; le tirage prend la couleur de la toile, toile vide sans effet, dilution et charge) ; azimut, rondeur, bavure, dégradé ; azimut interpolé par le plus court chemin |

| `FileFormatTests` (PRImaging) | DDS : BC1 (couleurs, trous), BC7 et BC6H unis, pixels simples, cubemap en demi-flottants, fichier coupé ou format inconnu refusés ; cubemap de jeu retourné ; Radiance : orientations et ancienne compression ; PFM |
| `PaintMediaTests` (PRCore) | Bleu + jaune = vert (mélange pigmentaire), extrémités, gris neutre et HDR gardés ; sillons des poils, pinceau vide qui se casse, une touffe pour 2,2 texels au plus ; bourrelet éclairé d'un côté, ombré de l'autre, plus petit pinceau presque vide ; gros pinceau au bord net (1,5 texel), petit pinceau au bord d'origine ; aquarelle mélangée par masse ; tache étalée seulement sur papier mouillé, en franges ; séchage ; mine dure plus claire et saturation du graphite, grain du papier ; ton franc d'une mine tendre à pression ordinaire, grain aussi gros que le trait atténué sans trous ; peinture épaisse couvrante, mélange au frais seulement ; coulures vers le bas, déterministes ; pinceaux livrés à médium |
| `WetMapTests` (PRStorage) | Le trait mouille la carte puis sèche ; un trait récent prolonge, un ancien ne raccourcit pas ; annuler sèche ; la gomme ne mouille pas ; huile qui reprend le rouge frais dessous et couvre le sec |
| `MediumGPUTests` (PREngine) | **Aquarelle sur papier mouillé (étalement, auréoles, masse de pigment), huile à poils, peinture ronde et graphite (grain atténué par le rayon du trait) : GPU contre CPU** |
| `WatercolorTests` (PRCore) | Bord plus foncé que l'intérieur, voile pâle et effiloché au-delà d'un bord franc, motif qui ne se répète pas, un tirage par trait sur le même papier ; scènes d'exemple sans trou ni valeur impossible |
| `PanoramaScanTests` (PRImaging) | Assemblage du scan ; balayage serré dans une pièce carrée avec un meuble à 80 cm, profondeur estimée et points en partie faux : plus juste qu'avec une distance commune ; profondeur mise à l'échelle malgré des points faux ; petits trous fermés bouchés, grands vides gardés ; pas de point flottant au bord d'un objet ; photo couchée remise debout ; couverture pendant le balayage |
| `SmokeTest` (App, simulateur d'iPad en CI) | L'app s'ouvre, crée une toile et trace un trait avec chaque pinceau (médiums chacun sur sa ligne, repassés d'une autre couleur ; les autres en petit à droite) ; image de la toile 4K récupérée par la CI puis la gomme, affichage à faible latence compris ; retour à la galerie et relecture des vignettes |
| `PSDWriterTests` (PRImaging) | PackBits aller-retour ; PSD relu : en-tête, calques (modes, opacité, visibilité, nom Unicode), longueurs des canaux, image composée décodée |
| `ForeignBrushTests` (PRImaging) | Pinceau et pipe GIMP, pinceau GIMP calculé, PackBits, ABR versions 1-2 (brut et compressé, tampon calculé passé) et 6 (échantillon, préréglage nommé, espacement, angle, rondeur, réglages ignorés), préréglages Krita (rond calculé, image embarquée, opacité, pression) |

Aquarelle : les deux derniers cas de `StrokeMaskGPUTests` (GPU contre CPU).
Bords humides : `StrokeMaskTests.testWetEdgesDarkenTheSoftEdge` (CPU) et `StrokeMaskGPUTests` (GPU contre CPU).
Doigt : `SpatialToolTests.testSmudgeKeepsCoverageAndBlurs` (couverture gardée, flou de la couleur reprise).
Animation et performances (PRCore) : `AnimationTests` (ligne de temps et plage, pistes et courbes, boucle, angle au plus court, interpolation des lumières, effets déterministes et bornés, **position du soleil** contre des valeurs connues — équinoxe à l'équateur, solstice à Paris —, nord devant, cycle jour / nuit) ; `PerformanceLogTests` (statistiques, fenêtre glissante, temps GPU tardif, rapport JSON, hystérésis de la qualité adaptative).


## Suites actuelles (PREngine) — sautées sans GPU

| Suite | Vérifie |
|---|---|
| `PanoramaRendererTests` | Compilation du shader ; vue dépliée identique à la texture au pixel près ; gros plan lisse, sans marches (lecture bicubique) ; vue sphère conforme aux directions CPU, couture comprise (moins de 2 % d'écarts d'un texel aux frontières) ; valeurs affichées dans [0, 1] pour les quatre courbes à +6 EV |
| `SelectionDisplayTests` | Hors sélection assombri dans le shader ; aperçu du contenu flottant déplacé |
| `WarpAndGuidesTests` | Rotation GPU contre référence CPU, puis annulation exacte ; guides (horizon tracé, rien entre les lignes) ; aperçu de rotation dans le shader |
| `DisplayTextureTests` | Réduction 2×, calque brut sans fond ; tuile d'une couleur posée d'un coup, comme décodée (pleine et réduite) |
| `BrushEngineTests` | Pinceau GPU contre référence CPU (fusion perceptuelle et linéaire, pôle, couture, HDR, gomme) |
| `FilterEngineTests` | **Les ajustements GPU contre `Adjustment.apply`** ; flou, bruit et aberration chromatique GPU contre CPU ; flou de mouvement et netteté laissent un aplat intact ; bloom (rien sous le seuil, halo autour du HDR) ; aperçu en direct dans la toile, annulé sans trace puis appliqué |
| `GradientGPUTests` | **Dégradé GPU contre `TiledLayer.applyGradient`** (linéaire et radial, perceptuel et linéaire, sur un calque peint) ; dans la toile : copie de départ de GPU à GPU, résultat recopié dans la texture du calque actif identique au calque relu, enregistré, annulé au bit près, limité à la sélection (rien ne bouge hors sélection) |
| `BrushTipGPUTests` | **Forme tournée et grain triplanaire : kernel GPU contre `DabEvaluator`** (équateur, couture, pôle, HDR) |
| `StackCanvasTests` | **Shader contre compositeur CPU pour les 26 modes × 2 espaces** (chemin GPU) ; chemin CPU (Produit au-dessus, masque) ; peinture du masque ; trait GPU annulé sans trace, validé identique au calque CPU, annulé par l'historique ; verrou alpha GPU = CPU |
| `PaintDynamicsGPUTests` | **Trait à couleur variable : GPU (`stampMaskColor`) contre CPU** ; **anticipation sans trace** : un trait avec des prédictions fausses (tuiles neuves et tuiles du trait) finit identique au trait sans prédiction, couleur fixe et variable ; **fusion Multiplier : GPU (`blendMultiply`) contre CPU**, couleur fixe et variable |
| `OnionSkinGPUTests` | **Pelures d'oignon : shader contre la référence CPU** (« over » prémultiplié de `OnionSkin.build` sur la toile) ; rien sans le drapeau |
| `ManyLayersTests` | **30 calques en 26 modes, parsemés de détails : image GPU contre compositeur CPU à chaque étape** — premier affichage, changement de calque (image juste dès la première image, *dessous* refait ensuite), trait sous 26 modes, annulation, autre calque modifié, trait dans une sélection (chemin GPU gardé), calque caché, déplacé, calque vide ajouté, dernier calque actif (image gardée puis calque montré à part, 29 calques dessous en deux passes), base active (29 calques au-dessus), puis son opacité changée (image recomposée en deux passes) ; texture du calque actif identique à ses pixels après chaque changement (tuiles vides effacées sur le GPU) ; temps des images en lignes « PERF » |
| `PerformanceBenchmarks.testThirtyLayersWithModesAt8K` | Mesures sans seuil sur une toile 8K de 30 calques en modes : premier affichage, quatre changements de calque (première image, images avant que *dessous* soit refait), première image d'un trait (création des textures du trait) et pire image ensuite, fin du trait sur le fil principal et compression restant à attendre, pire image d'un autre trait, enregistrement complet, puis après un trait : relevé (fil principal) et écriture (arrière-plan), vignette d'un calque, calque caché, calque ajouté ; trois tuiles de l'image finale contre le compositeur CPU |
| `ToolPerformanceBenchmarks.testEachToolAt8KWithThirtyLayers` | Mesures sans seuil, outil par outil, sur une toile 8K de 30 calques en modes (étape « Banc d’essai de performance », Release) : pinceau (rond dur, aquarelle, huile), gomme, doigt, clonage, pinceau d’effet, déformer, remplissage, dégradé, sélection au lasso puis trait dans la sélection. Pour chaque geste de 80 événements : première image, pire, moyenne, fin du trait sur le fil principal, compression restante, annuler, recomposition. Vérifie que chaque outil a modifié le calque. Lignes « PERF outil » reprises dans docs/OUTILS.md |

## Suites actuelles (PRImaging)

| Suite | Vérifie |
|---|---|
| `ExportTests` | Aller-retour EXR pour toutes les variantes (half ou float, aucune ou ZIP, avec ou sans alpha, dernier bloc incomplet), exact ; ZIP plus de 2× plus petit sur un dégradé ; **relecture par ImageIO** des EXR (toutes variantes) et du Radiance ; aller-retour Radiance (pixels bruts et RLE) dans la précision RGBE ; RLE ; zlib, Adler-32 et prédicteur ; export d'un calque identique à la source, en 2 bandes, sans fichier temporaire restant ; HDR à plus de 45 dB de PSNR ; export réduit et transparent ; annulation sans fichier |

| `FullExportTests` | **PNG 8/16, TIFF 16/32 et JPG relus par ImageIO** (valeurs exactes à l'arrondi près, HDR conservé en TIFF) ; orientation (lacet = décalage exact, miroir) ; cubemap : aller-retour face/direction, centre de chaque face, croix et bande ; lot de résolutions ; annulation sans fichier pour PNG, TIFF, JPG ; courbes de tone mapping |
| `ImportConversionTests` (PRImaging) | Conversion en PNG à l'import : DDS ordinaire gardé à l'identique, Radiance HDR ramené sous le blanc en gardant l'ordre des lumières (ombres non bouchées), PFM converti, PNG lu tel quel. Cubemaps : Unreal (Z en haut) reconnu, DirectX et OpenGL non ; posé à l'endroit (devant, ciel, sol) ; capture DDS d'Unreal en demi-flottants lue opaque avec la couleur de son sol ; alpha d'un DDS flottant ignoré |
| `ImportTests` | Décodage PNG (linéaire), EXR (notre lecteur et ImageIO avec alpha corrigé), HDR ; panorama identique à même taille, réduction, lacet ; recadrage et marges d'une image carrée ; **aller-retour équirect → cubemap → équirect** (> 30 dB) ; croix découpée = six faces ; ordre de la bande ; détection des dispositions |

| `BrushAndTimelapseTests` | Faux `.brush` (ZIP stocké et deflate, archive NSKeyedArchiver) : nom, opacité, espacement, rotation, grain, pression repris, clé inconnue signalée, forme lue ; `.brushset` à deux pinceaux ; `.prbrush` aller-retour ; valeurs de Minke (rondeur neutralisée par son minimum, pas de mélange humide sans dilution, mode Multiplier, forme secondaire inversée) ; PNG → forme et grain inversé ; **timelapse** : captures, export HEVC déplié et sphère (codec et durée vérifiés par AVFoundation), copie et rechargement avec le projet |
| `AnimationExportTests` | Métadonnées sphériques : boîte `uuid` dans la piste vidéo, tailles relisibles, décalage `stco` corrigé quand `mdat` suit `moov`, fichier sans `moov` refusé ; séquence EXR numérotée `_0001` (une couleur par image, pile d'origine intacte, reprise sans réécrire) ; **vidéo 360 relue par AVFoundation** (une piste, taille, durée, boîte sphérique) |

## Suites actuelles (PRStorage)

| Suite | Vérifie |
|---|---|
| `DeferredWorkTests` | Fin de trait compressée en arrière-plan (`replaceTilesDeferred`, `endOperationDeferred`) : mêmes deltas et mêmes pixels que l'opération ordinaire (tuile changée, inchangée, nouvelle, vidée, devenue d'une couleur), tuiles gardées compressées ; historique qui range un trait différé à sa place (opération suivante après lui, annuler l'attend, branche à rétablir effacée) ; relevé d'enregistrement écrit après d'autres changements : le paquet tient l'état du relevé, l'enregistrement suivant l'état le plus récent |
| `FloodFillReferenceTests` | Remplissage et sélection automatique accélérés (décision par tuile en parallèle, travées, tuiles d’une couleur) contre l’algorithme d’origine gardé dans le test : même zone au pixel près (tuiles entières et partielles, couture, pôles, trous, seuils 0 à 0,25) et mêmes pixels après remplissage (perceptuel et linéaire) ; tuiles vides ou d’une couleur remplies restent d’une couleur |
| `TiledLayerTests` | Calque 16K vierge sans aucune tuile ; dab identique à la toile de référence (arrondi en demi-flottants) ; petit dab limité aux tuiles voisines ; dab au pôle (toute la rangée) et sur la couture ; remplissage uniforme et vidage ; recompression sans perte ; calque RGBA8 |
| `LayerStackTests` | Ajouter, déplacer, grouper, dégrouper, supprimer (dernier calque protégé) ; plafond de 50 et duplication indépendante ; annulation de structure ; modes et visibilité dans le composite ; écrêtage, masque, isolation des groupes ; fusion et aplatissement fidèles et annulables ; projet v2 aller-retour et lecture d'un v1 ; **panneau refait** : déplacer sous une ligne (groupe déplié, replié, refus dans lui-même), grouper plusieurs éléments, verrou hérité du groupe, copie au même nom et verrou, référence unique, fusion de plusieurs calques fidèle et annulable, verrou, référence, repli et arrière-plan enregistrés, sélection depuis un calque, remplissage guidé par la référence |
| `DeformationToolTests` | Liquify pousser (le contenu avance), tourbillon, pincer et gonfler (centre fixe) ; pose d'une image face à une direction ; distorsion qui déplace le contenu |
| `SphericalLassoTests` (PRCore) | Lasso rempli sur la sphère : bande qui fait le tour de l'horizon (dans les deux sens, plus large que la moitié de la sphère), bande par les pôles, ligne autour de l'horizon (petite calotte), lasso sur la couture et autour du zénith |
| `SelectionMaskTests` | Lasso qui fait le tour de la pièce, sans coupure ; sélections par formes depuis deux vues, ajout, retrait, inversion, effacement ; adoucissement ; sélection automatique ; pinceau limité à la sélection ; contrainte d'une opération ; transformation du contenu et de la sélection ; copie masquée |
| `SpatialToolTests` | Remplissage dans un anneau, à travers la couture et le pôle, seuil ; dégradé radial ; clonage par rotation ; doigt qui traîne la couleur ; rotation CPU ; entrée d'historique multi-calques |
| `BatchTransferTests` | Clonage et déformer (pousser, tourbillon, pincer) par événement, sur une copie décodée des tuiles, contre les mêmes dabs posés un à un : mêmes tuiles touchées, mêmes pixels à l’arrondi des demi-flottants près ; le lot s’enregistre et s’annule au bit près |
| `FilterReferenceTests` | Ajustement limité aux tuiles peintes et journalisé ; **flou séparable contre vrai flou sphérique** ; aplat conservé par le flou ; bruit (transparent intact, grain, monochrome) |
| `ProjectLibraryTests` | Noms nettoyés et numérotés ; vignette gardée par les enregistrements ; duplication et renommage avec leurs instantanés ; dossiers d'instantanés hors de la liste des projets ; suppression complète ; un instantané garde son contenu quand le projet est réenregistré |
| `UndoRedoTests` | 12 opérations annulées puis rétablies, chaque étape identique octet par octet ; branche à rétablir effacée par une nouvelle opération ; opération vide non enregistrée ; plafond de pas |
| `ProjectPackageTests` | Sauvegarde (deux fois, avec remplacement) puis chargement exacts au bit près, métadonnées des calques comprises ; manifest manquant refusé |
| `OperationJournalTests` | Ajout, lecture par index, écriture après lecture en fin de fichier, relecture complète |
| `SpillTests` | Tuiles déversées relues à l'identique ; peindre dessus, annuler et rétablir restent exacts ; `unspillAll` ne laisse aucun fichier ; un calque déversé se sauvegarde normalement ; historique déversé exact au bit près ; fichiers d'historique supprimés avec les entrées |
| `MemoryBudgetManagerTests` | Mémoire suffisante : rien ne bouge ; pression critique : déversement sauf la zone de travail, contenu intact, conseil de fusion, purge ; mémoire inconnue : plafond résident et simple recompression |
| `FreeTransformTests` | Transformation libre : identité et boîte ajustée (plan rectiligne ou équidistant), mêmes résultats que l'ancienne transformation et l'ancienne distorsion, aller-retour avec coins, maillage et déplacement, maillage qui suit le doigt, retournement, échelle par coin et par côté, boîte seule tournée sans bouger le contenu, Rétablir |
| `FreeTransformPixelsTests` | Découpe, déplacement, collage : une seule entrée d'historique qui rend le calque d'origine au bit près, la sélection suit ; calque entier ; trois filtres ; bicubique sans valeur négative |
| `FreeTransformGPUTests` | Aperçu GPU (coins, rotation, maillage, déplacement) égal au collage CPU sur plus de 99,5 % des pixels |
| `FrameAnimationTests` | Rotation autour de la verticale **exacte au pixel près** (couture comprise, décalages alignés ou non sur les tuiles, négatifs) ; cellules montrées à leur image, image vide après la dernière ; pistes d'opacité et de visibilité ; lacet : copie tournée, base intacte et enregistrée, cache vidé ; lumière animée demandée à l'écran, rastérisée à l'export = rendu direct ; pelures teintées (rouge avant, vert après) ; **projet v3 aller-retour** (cellules, pistes, ligne de temps, base et non l'image calculée) ; enregistrement incrémental ; duplication profonde ; **inclinaison et roulis** : copie tournée en parallèle = référence `rotateContent`, une lune inclinée de 30° est montée de 30°. `FrameAnimationBenchmarks` : temps d'une rotation et des pelures en 4K |
| `LightToolsTests` | Anneau (trou au centre, plein dans la bande, rien au-delà) ; anneau et softbox en dégradé à **énergie constante** (2^EV quelle que soit la forme) ; dégradé plus fort en haut ; cache noir et opaque ; **extraction du soleil** d'un ciel peint (position à 0,3° près, taille, énergie à 0,2 EV, couleur) puis retrait (le ciel le remplace) ; rien dans un calque terne ; placement par le reflet (centre de la sphère chrome = derrière la caméra) ; anciennes lumières relues |
| `HDRMergeTests` | Trois photos écrêtées à 1 (1/8, 1, 8, ordre mélangé) : expositions retrouvées, radiance retrouvée à 3 % sur 12 EV, valeurs au-delà de la photo la plus sombre gardées ; tailles différentes refusées |
| `ScanMeterTests` (PRImaging) | Gris moyen lu ; coin sombre (−3 EV) éclairci par pas d'au plus 0,5 EV jusqu'au gris moyen, puis arrêt ; petit écart ignoré ; grande fenêtre brûlée : on assombrit |
| `PanoramaScanTests` (PRImaging) | Les 40 repères couvrent toute la sphère à 24,5° près ; bords du meuble sur une grille grossière (une case = 4 pixels) : moins de 30 % de pixels faux dans la bande du bord (valeur imprimée « SCAN bord du meuble ») ; ampoule retrouvée depuis la moins sombre des photos non brûlées ; le cercle n'efface que ce qu'une photo voit, et seulement sous lui ; couverture comptée depuis le centre du scan (iPad décalé) ; bord d'objet : les deux distances candidates ; scène connue photographiée dans toutes les directions : retrouvée à 5 %, sans trou, lampe à 12 retrouvée ; photos d'exposition et de teinte différentes, bords sombres : lumière égale à 0,2 EV près ; orientations fausses de 0,5° corrigées ; iPad qui se déplace de 20 cm dans une sphère de 1,5 m ; directions non vues transparentes ; arrêt ; recentrage; photo plus claire : zones sombres reprises au même niveau, et sans tache blanche si son exposition est mal annoncée |
| `CameraPathTests` | Vue plate : la caméra visant une tache la met au centre, à l'opposé rien, décalée la tache est du bon côté ; interpolation de caméra par le plus court chemin ; exposition animée ; ligne de temps sans ces pistes relue |

## Mesures sur l'appareil

Les runners n'ont pas de GPU fiable, et la latence, la mémoire réelle et les fps ne se mesurent que sur l'iPad.
Paul installe le `.ipa` avec Sideloadly et relève les chiffres des écrans de spike.
Les profils Instruments demandés par le cahier des charges sont impossibles sans Mac. Ils sont remplacés par l'instrumentation intégrée à l'app (`os_signpost` + affichage des temps à l'écran).
Depuis le 2026-12-10 : Préférences > **Mesures de performances** affiche la cadence, les temps CPU et GPU, le 99e centile, les saccades par activité et la latence Pencil → image ; « Rapport » écrit `Exports/Rapport-performances.json`, à envoyer après une séance qui rame.

### Interface de la toile, à vérifier sur l'iPad

Pas de test automatique d'interface. À contrôler : la bulle n'apparaît que pendant le geste sur la jauge ; le point passe de la taille à l'opacité ; les ronds pinceau et gomme
ouvrent les pinceaux récents au second toucher ; la paume ne déclenche pas la barre pendant un
trait ; ajout, retrait et ordre des raccourcis, retrouvés au relancement ; chaque entrée de la barre du haut et du « + » ouvre son panneau à côté du bouton ; portrait et paysage ; mode gaucher ; barres de sélection et de transformation.

Écrans redessinés le 2026-12-12 : **Couleurs** (carré, barre de teintes, intensité et température, les quatre tiroirs, échange avec la
couleur secondaire) ; **Calques** (œil, réglage du mode ouvert sous la ligne, actions du bas sur un ou plusieurs calques, glisser à gauche
et à droite, déplacer, menu du calque actif) ; **Galerie** (créer, choisir la taille, importer, renommer, dupliquer, supprimer) ;
**Pinceaux** (défilement des jeux, « Tous les jeux », pinceau en cours entouré) ; **Réglages du pinceau** (essai pendant le réglage, six
onglets en portrait et en paysage, pinceau double, enregistrer, « Peindre avec ») ; **sélection et transformation** (rangée entière
visible en portrait, « Valider », poignées blanches lisibles sur fond clair et sombre).

**Scan de l'environnement** (2026-12-13), à vérifier sur l'iPad : autorisation acceptée puis refusée ; ronds bien accrochés au décor en
paysage et en portrait ; photo automatique ; flèche vers le prochain rond ; haut et bas du panorama ; raccords entre photos, dans une
grande pièce et dans une petite ; fenêtre et lampe allumée (exposition baissée, elles ne sont plus blanches) ; arrêt avant la fin ; Annuler pendant l'assemblage ;
depuis la galerie et depuis une toile ouverte ; durée de l'assemblage et mémoire en 8K.

**Scan au geste libre** (2026-12-18), à vérifier sur l'iPad : filmer comme dans la vidéo de Paul (vite, vers le sol et le plafond, sans surveiller la hauteur) ; photos prises sans « Descends un peu l'iPad » ; peu de flou ; vignettes présentes dans la galerie après un scan.

**Scan avec profondeur** (2026-12-17), à vérifier sur l'iPad : même bureau que le scan du 2026-12-17, écrans, clavier et personnes entiers, murs droits ; contours des objets proches ;
iPad en paysage et en portrait ; échauffement et fluidité pendant le balayage ; durée de l'assemblage.

**Scan et pipette** (2026-12-14, distance commune le 2026-12-15), à vérifier sur l'iPad : même pièce qu'au premier essai, murs et sol droits (plus d'ondulations), pas de tache blanche sur les zones sombres, lumière et raccords ; indications « Décale
l'iPad… » dans le bon sens en paysage et en portrait ; photos refusées trop loin ; photo sombre seulement devant une lampe ou une
fenêtre ; durée d'assemblage et mémoire en 8K. Pipette : appui long d'un doigt, loupe au-dessus du doigt, elle suit et la toile ne
bouge pas ; près du haut et des bords de l'écran ; couleur prise au lâcher ; même chose avec « dessiner au doigt ».
