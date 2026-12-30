# Architecture

## Modules

| Module | Rôle | État |
|---|---|---|
| `PRCore` | Vecteurs, projections équirectangulaires, plan tangent, échantillonnage des traits, couleur, budget mémoire, rasteriseur CPU de référence | Spike phase 1 |
| `PRStorage` | Calques en tuiles éparses, compression LZFSE, historique par deltas, paquet `.prrange`, journal d'opérations | Phase 1 (déversement disque à venir) |
| `PREngine` | Metal : pinceau, composition, filtres, sondes mémoire | Sonde mémoire seulement |
| `PRImaging` | Codecs EXR / HDR / PNG / TIFF, cubemap, export en flux | Phase 7 |
| `PRUI` | Composants SwiftUI partagés | Phase 3 |
| `App` | Cible iPad | Écrans de spike |

Dépendances : `PRCore` ← `PRStorage`, `PRImaging` ← `PREngine` ← `PRUI` ← `App`. `PRCore` ne dépend de rien d'autre que `simd`.

## Conventions sphériques

- Direction `d = (x, y, z)` unitaire, **Y vers le haut**, la vue par défaut regarde vers **-Z**.
- Équirectangulaire : `u = atan2(x, -z) / 2π + 0.5`, `v = acos(y) / π`.
  - `v = 0` au zénith, `v = 1` au nadir ; `u = 0.5` face à -Z, `u = 0.75` vers +X ; la couture est à `u = 0 ≡ 1` (direction +Z).
  - Centre du texel `(x, y)` : `u = (x + 0.5) / W`, `v = (y + 0.5) / H`.
- Latitude `= asin(y)`, longitude `= atan2(x, -z)` ∈ [-π, π].
- Testé : aller-retour pixel → direction → pixel aux pôles, à la couture et aux coins (`ProjectionTests`).

## Pinceau sphérique sans distorsion

1. La taille du pinceau est un **rayon angulaire** r (radians).
2. Le trait est échantillonné **sur la sphère** : les centres des dabs sont espacés d'un angle constant le long des grands cercles (slerp), voir `SphericalStrokeSampler`.
3. Pour chaque dab, la zone touchée (`EquirectSpan`) est la bande de latitude `lat ± r` et, en longitude, `±asin(sin r / cos lat)`. Si la calotte englobe un pôle, on prend les rangées entières. Les colonnes bouclent sur la couture (une ou deux plages).
4. Chaque texel de cette zone est projeté dans le **plan tangent** au point d'impact (`TangentFrame`, projection azimutale équidistante). La distance au centre y est exactement l'angle sur la sphère, et l'axe y suit le nord local. La forme et le grain du pinceau s'échantillonnent dans ce plan : un disque y est un cercle sur la sphère, quelle que soit la latitude.
5. Bord antialiasé sur ±½ texel angulaire (π/H).

Validé par `SphericalBrushTests` :
- l'empreinte bornée est identique au parcours de toute la toile, aux pôles et sur la couture ;
- l'aire peinte pondérée par l'angle solide correspond à la calotte, à 1,5 % près ;
- le rayon atteint est le même dans 16 secteurs d'azimut, à un texel près.

Le kernel Metal (phase 3) reprendra exactement ce calcul, et sera testé contre `SphericalRasterizer`.

## Mémoire

- Calque plein à 16K : RGBA8 = 512 Mio, RGBA16F = 1 Gio, RGBA32F = 2 Gio.
- `MemoryBudget.guaranteedLayers` donne le pire cas : tous les calques pleins et résidents, plus 3 équivalents-calques de travail (cache dessous, cache dessus, tampon de trait) et 400 Mio de réserve.
- L'écran « Mémoire » du spike mesure `os_proc_available_memory` sur l'appareil et alloue de vraies textures Metal jusqu'à l'échec.

## Stockage (PRStorage)

### Calques tuilés (`TiledLayer`)

- Tuiles de 256² (D2, `TileSize.side`), coordonnées `TileCoord(level, x, y)` ; `level` 0 = résolution de travail, les niveaux suivants serviront au LOD.
- Format par calque (D3) : `rgba16Float` (demi-flottants linéaires prémultipliés, 8 o/px) ou `rgba8` (sRGB prémultiplié, 4 o/px, écrêté à [0, 1]).
- Chaque tuile est dans l'un de ces états :
  - absente : jamais peinte ou revenue à transparent, elle n'occupe rien ;
  - uniforme : un seul pixel brut ;
  - pixels : décompressée, en cours de travail ;
  - compressée : LZFSE en mémoire.
- `putPixels` normalise automatiquement : une tuile uniforme est réduite à un pixel, une tuile transparente est supprimée. `compact(keeping:)` recompresse les tuiles hors de la zone de travail.
- Le pinceau (`stamp`) calcule d'abord la couverture du dab sur chaque tuile de l'`EquirectSpan` : une tuile que le dab ne touche pas n'est ni créée ni enregistrée. Il applique ensuite le même `DabEvaluator` que la toile CPU de référence. Testé : résultat identique à la référence, arrondi en demi-flottants.

### Historique (`UndoRedoManager`)

- `perform(name, on: layer) { … }` encadre une opération : `beginOperation` mémorise l'état d'avant (`TileState`) de chaque tuile au premier contact, `endOperation` produit les `TileDelta` (avant/après) des seules tuiles réellement changées.
- Annuler applique les états « avant », rétablir les états « après » : c'est exact au bit près, sans rejouer de trait.
- Plafond par défaut de 1 000 pas. Une nouvelle opération efface la branche à rétablir.
- `spill(keepingRecent:)` écrit sur disque les entrées éloignées de l'état courant, en encodage binaire des deltas. Annuler ou rétablir les relit au besoin, et leurs fichiers sont supprimés quand les entrées disparaissent.
- **Traits différés** (`record(_:layerID:deferred:)`) : un trait arrive avec des `DeferredDeltas` encore en compression. Il efface tout de suite la branche à rétablir, puis il est rangé à sa place dès que ses deltas sont prêts (`settleDeferred(waiting: false)`, appelé par l'app). Toute autre opération, annuler ou rétablir l'attend d'abord.

### Déversement et budget mémoire (`MemoryBudgetManager`)

- Une tuile peut être **déversée** : compressée dans le `spillStore` du calque, elle n'occupe plus rien en mémoire. La lecture et l'écriture la rechargent de façon transparente, et l'écriture supprime son fichier.
- La pression se lit sur `os_proc_available_memory` sous iPadOS ; ailleurs, sur un plafond de mémoire résidente :

  | Pression | Seuil par défaut | Action |
  |---|---|---|
  | normale | plus de 1 Gio disponible | aucune |
  | élevée | moins de 1 Gio | recompression en mémoire des tuiles hors zone de travail |
  | critique | moins de 512 Mio | déversement des tuiles inactives de tous les calques et de l'historique ancien (20 entrées gardées autour de l'état courant) |

- Si la pression reste critique après ces actions, `MemoryReport.suggestMergingLayers` le signale, et l'interface doit avertir et proposer de fusionner des calques. On ne plante jamais en silence.
- Les tuiles de la zone de travail du calque actif ne sont jamais déversées.
- Une tuile déversée illisible arrête l'app avec un message explicite, plutôt que de laisser peindre sur des pixels perdus.
- L'app devra appeler `relieve` régulièrement et sur l'avertissement mémoire du système. Ce branchement arrive avec le moteur, en phases 2 et 3.

### Paquet de projet `.prrange`

```
Projet.prrange/
  manifest.json                         version, largeur, hauteur, taille de tuile, espace couleur, calques (id, nom, format, opacité, visibilité)
  layers/{uuid}/tiles/0/{x}_{y}.tile.lzfse   pixels bruts du format du calque, compressés
  layers/{uuid}/tiles/0/{x}_{y}.uniform      un pixel brut
  journal.bin                            journal binaire des opérations (timelapse)
```

- La sauvegarde écrit dans un dossier temporaire voisin, puis remplace l'ancien paquet d'un coup. Le journal est conservé.
- Le chargement vérifie la version et la taille de tuile, et décompresse chaque tuile une fois pour la valider.

### Journal d'opérations (`OperationJournal`)

Fichier binaire en ajout seul, de la forme `[tag][longueur][JSON]` (trait, gomme, remplissage, transformation, marqueur). Il sert au timelapse et à l'inspection, pas à l'annulation.

## Vues et rendu (phase 2)

### Vues (`ViewState`, PRCore)

- **Sphère** :
  - caméra au centre ; `yaw` vaut 0 vers -Z et grandit vers +X ; `pitch` est positif vers le haut, borné à ±89,9° ; `roll` n'agit que si l'horizon est déverrouillé ;
  - le champ de vision est vertical, de 20° à 150° ;
  - rotation caméra → monde : `Ry(-yaw) · Rx(pitch) · Rz(roll)`.
- **Dépliée** :
  - `unfoldedCenter` est l'uv équirectangulaire au centre de l'écran ; `unfoldedSpan` est la hauteur visible en v (1 = tout le panorama) ;
  - comme le panorama est 2:1, une unité de u occupe deux fois plus de pixels qu'une unité de v ;
  - le centre boucle sur la couture.
- **Fenêtre plane** : vue rectiligne verrouillée sur une des six faces (`CubeFace`), avec zoom et décalage du point principal (`flatShift`).
- **Dépliage** :
  - le morphing mélange les deux projections inverses : `normalize(mix(direction rectiligne, direction dépliée, t))`, avec t animé de 0 à 1 en 0,6 s (courbe smoothstep) ;
  - `prepareUnfold` centre la vue à plat sur la direction regardée, `prepareFold` fait regarder la caméra le centre de la vue à plat.
- `ProjectionParameters.direction(ndc:)` sert de référence CPU au shader : mêmes formules, en double précision. Il sert aussi au pinceau pour convertir un point de l'écran en direction.

### Rendu (`PanoramaRenderer`, PREngine)

- Les shaders MSL sont compilés au lancement (`makeLibrary(source:)`). On dessine un seul triangle qui couvre l'écran, et le fragment calcule la direction de chaque pixel.
- Échantillonnage :
  - u boucle (`repeat`), v est bloqué aux bords ;
  - le **niveau de mipmap est calculé explicitement** à partir de la taille angulaire d'un pixel comparée à celle d'un texel. Il n'y a donc pas de saut de dérivées sur la couture.
- Couleur : on multiplie par 2^exposition, puis on applique la courbe : **écrêtage par défaut (D12)**, ou AgX, ACES (Narkowicz) ou filmique (Hable). L'écran utilise `bgra8Unorm_srgb`, le matériel encode donc le sRGB.
- La vue Metal tourne à 120 images/s en continu. Le dessin à la demande viendra avec la passe de performance.

### Texture d'affichage et LOD (`DisplayTexture`)

- Le panorama du calque est mis en RGBA16F linéaire prémultiplié avec mipmaps, à partir des tuiles. Le **papier blanc est composé par le shader**, ce qui permet au pinceau GPU d'écrire directement dans cette texture. La pile de calques arrive en phase 4.
- La largeur est plafonnée à 8K (`maxWidth`) : une toile 16K est réduite par moyenne de blocs 2×2. Côté GPU, une toile 8K occupe environ 360 Mo avec ses mipmaps.
- Seules les tuiles modifiées sont renvoyées au GPU, et les mipmaps sont régénérées une fois par image si besoin.
- **Limite connue** : à 16K, l'affichage plafonne à 8K. Il manque encore une texture virtuelle par tuiles pour afficher le détail 16K au zoom maximum. C'est prévu avec la passe de performance, et il faudra le mesurer sur l'appareil.

## Peinture (phase 3)

### Fusion et couleur (PRCore)

- **D4** : par défaut, le mélange est **perceptuel** (`blendPerceptual`). La couleur de dessous est dé-prémultipliée, puis les deux couleurs sont encodées, mélangées en source-over et décodées ; le stockage reste linéaire prémultiplié. L'option `BlendSpace.linear` mélange en lumière linéaire.
- La courbe de transfert est **prolongée linéairement au-delà de 1** (pente 1,055 / 2,4) : elle reste continue et réversible pour les valeurs HDR.
- **Gomme** (`DabMode.erase`) : même forme et même moteur que le pinceau, avec `dst *= 1 − couverture × opacité`.
- **Pression** (`BrushSettings`) :
  - la taille varie de `minimumSize` à 1 (activé par défaut) ;
  - l'opacité peut aussi suivre la pression (désactivé par défaut) ;
  - le doigt compte comme une pression de 1 ;
  - l'espacement entre dabs suit le rayon courant.
- **Couleur** : `HSBColor` et `HexColor` travaillent sur les composantes encodées sRGB. La conversion en linéaire ne se fait qu'à la création du dab.

### Pinceau GPU (`BrushEngine`) et cycle d'un trait (`LayerCanvas`)

- **Kernel `stampDab`** : un dispatch par dab et par plage de colonnes de l'`EquirectSpan`, qui boucle sur la couture et prend les rangées entières aux pôles. Les dispatchs sont sérialisés dans l'ordre des dabs. Le calcul reproduit `DabEvaluator` et `SphericalRasterizer.apply`. Testé : à moins de 0,01 de la référence CPU, sur plus de 99,9 % des valeurs, dans les deux espaces de fusion.
- **Pendant le trait** : les dabs s'accumulent et sont peints à l'image suivante, dans la texture du calque. La latence est donc d'une image, sans prédiction pour l'instant.
- **Fin du trait** : on attend le GPU et on relit les tuiles touchées dans le calque CPU (en parallèle, `DisplayTexture.readTiles`). Le calque CPU reste ainsi la source de vérité (sauvegarde, historique, déversement).
  - Les deltas de l'historique sont compressés en arrière-plan (`StackCanvas.endStrokeDeferred` → `TiledLayer.replaceTilesDeferred` → `DeferredDeltas`) : les tuiles d'avant et d'après sont relevées en clair, sans copie, puis compressées en parallèle hors du fil principal. Avant, lever le Pencil compressait deux fois chaque tuile touchée sur le fil principal.
  - Les tuiles d'après restées telles quelles gardent ensuite leur version compressée (`adoptPacked`) : plus rien à compresser au trait suivant ni à l'enregistrement.
- **Trait annulé** (second doigt, pipette, geste d'historique) : on recopie les tuiles touchées depuis le calque CPU, qui n'a pas changé. Il ne reste aucune trace.
- **Repli CPU** si la texture n'est pas à pleine résolution (toile > 8K) ou si le calque est en 8 bits.

### Gestes (App)

| Geste | Action |
|---|---|
| 1 doigt ou Pencil | Peindre ou gommer (pression du Pencil) |
| Second doigt posé pendant un trait | Le trait commencé est annulé |
| Appui long 1 doigt (0,5 s) | Pipette (couleur affichée, composée sur le papier) |
| Pincer, glisser à 2 doigts, tourner | Navigation (phase 2) |
| Double tap 2 doigts | Annuler |
| Double tap 3 doigts | Rétablir |
| Maintien 2 doigts (0,6 s) | Annulation rapide continue |

## Export et fichiers (MVP)

### Codecs (PRImaging)

- **OpenEXR** (`EXRWriter` / `EXRReader`) :
  - image simple partie en lignes, version 2, lignes croissantes ;
  - canaux par ordre alphabétique : (A,) B, G, R, en half ou float ;
  - compression aucune (1 ligne par bloc) ou ZIP : blocs de 16 lignes, octets pairs puis impairs, différences +128, flux zlib (DEFLATE du framework Compression avec en-tête et Adler-32) ;
  - un bloc qui ne rapetisse pas est stocké brut, comme le prévoit OpenEXR ;
  - attributs requis écrits : `channels`, `compression`, `dataWindow`, `displayWindow`, `lineOrder`, `pixelAspectRatio`, `screenWindowCenter`, `screenWindowWidth` ;
  - PIZ n'est pas géré (D10).
- **Radiance** (`RadianceWriter` / `RadianceReader`) :
  - RGBE, en-tête `#?RADIANCE`, `FORMAT=32-bit_rle_rgbe`, orientation `-Y H +X W` ;
  - RLE « nouveau style » par canal pour des largeurs de 8 à 32 767 pixels, pixels bruts sinon.

### Export en flux (`PanoramaExporter`, `LayerRowSource`)

- Le calque est lu par **bandes de 256 lignes** (une rangée de tuiles), réduit par moyenne de blocs (1, 2, 4 ou 8), puis composé sur le papier blanc ou laissé transparent. L'image entière n'est jamais en mémoire : une bande fait 64 Mo à 16K.
- Le fichier est écrit à côté sous un nom temporaire (`.nom.partial`), puis renommé une fois complet. Annuler ou échouer le supprime.
- La progression est donnée par bande, et le rappel peut annuler l'export.
- Dans l'app, l'export tourne dans une tâche détachée. La feuille d'export est modale : personne ne peint pendant ce temps.
- Orientation, cubemap, PNG, JPG, TIFF et lot de résolutions : voir « Import et export complets (phase 7) ».

### Import et export complets (phase 7)

- **Formats d'export** (`PanoramaFormat`) :
  - EXR et HDR comme au MVP ;
  - **PNG 8/16 bits** (`PNGWriter`, maison) : un seul flux zlib continu (`ZlibStream`) réparti en blocs IDAT, filtre « Up », chunk sRGB, alpha droit ;
  - **TIFF flottant 16 (half) ou 32 bits** (`TIFFWriter`, maison) : bandes de 16 lignes en Deflate, alpha associé (prémultiplié comme le calque), IFD écrit à la fin ; TIFF classique, donc refusé au-delà de 4 Gio (16K en 32 bits RGBA : utiliser EXR) ;
  - **JPG** par ImageIO, avec un `CGDataProvider` séquentiel qui fournit les lignes à la demande. ImageIO peut garder toute l'image en mémoire pendant l'encodage : à surveiller en 16K.
- PNG et JPG sont des formats d'écran : `DisplayTransform` (exposition, courbe écrêtage/AgX/ACES/filmique, sRGB) leur est appliqué. `ToneMapping.apply` est la copie CPU exacte des courbes du shader. EXR, HDR et TIFF restent en HDR linéaire.
- **Orientation** (`ExportOrientation`, `OrientationPreset`) : lacet et miroir. En équirectangulaire, le lacet est arrondi au pixel et appliqué par décalage de ligne, donc sans perte.
  - Préréglages : le devant de l'app (u = 0,5) arrive face à l'axe avant du logiciel.
  - **Blender** : son shader met +Y (la vue de face) en u = 0,25, d'où −90°.
  - **Unity** : le shader Skybox/Panoramic met +Z en u = 0,25, d'où −90°.
  - **UE5** : 0°, supposé avant +X au centre, non vérifié.
  - Ces conventions sont lues dans les shaders : à confirmer une fois dans chaque logiciel.
- **Cubemap** (`PanoramaLayout`, `CubemapFace`) :
  - six fichiers (_px … _nz), croix 4 × 3 ou bande 6 × 1 ;
  - convention OpenGL (+Y en haut), dans le repère exporté (orientation comprise) ;
  - côté de face = largeur / 4 / réduction ;
  - échantillonnage bilinéaire du composite pleine résolution par `CompositeSampler` (cache de 96 tuiles, 96 Mo), suréchantillonné n × n quand on réduit ;
  - les lignes sont produites face par face pour les écrivains en flux.
- **Lot de résolutions** : `exportBatch`, un fichier par réduction, suffixé `_8K`, `_4K`…
- Feuille d'export : format et options, calques visibles ou calque actif seul, papier, disposition, résolutions cochées, orientation (préréglage + décalage de lacet + miroir), exposition et courbe pour PNG et JPG.
- **Import** (`ImageDecoder`, `PanoramaImport`) :
  - décodage par ImageIO dans un contexte flottant sRGB linéaire étendu prémultiplié : PNG, JPG, HEIC, TIFF, PSD aplati, et les EXR que notre lecteur ne connaît pas ;
  - Radiance et EXR (aucune compression, ZIP, ZIPS) par nos lecteurs ;
  - ImageIO lit l'alpha EXR comme droit et le prémultiplie une seconde fois : on le corrige ;
  - image entière en mémoire, plafond 16K × 8K ;
  - **conversion à l'import** (`ImportConversion`, 2026-12-23) : un Radiance (.hdr, .hdri), un DDS ou un PFM est converti en
    PNG 8 bits sRGB puis relu comme un PNG. Avec du HDR (un pixel sur mille au-delà de 1,05, ou un au-delà de 4) : exposition
    automatique (moyenne géométrique de la luminance → 18 %, ±6 EV au plus, commune aux six faces d'un cubemap) puis courbe
    ACES ; sinon simple encodage. Les EXR restent en HDR ; `ImageDecoder` garde les valeurs telles quelles (pinceaux, tests).
- Les trois modes, chacun sur un nouveau calque, en une entrée d'historique :
  - **A, panorama** : rééchantillonné à la taille du projet, avec moyenne de n × n points quand on réduit et bouclage horizontal. Si l'image n'est pas en 2:1 : recadrage, marges transparentes ou étirement. Rotation au choix.
  - **B, image plate** : `placeImage` (projection rectiligne face au centre de la vue), avec la largeur angulaire au choix.
  - **C, cubemap** : six fichiers (ordre déduit des noms px/posx/right…), croix horizontale ou verticale, ou bande, détectée d'après les proportions ; reconversion par `CubemapFace.locate`.
    Repère des faces (`CubemapConvention`) : OpenGL (l'app), DirectX (Unity, jeux : −Z inversé) ou Unreal Engine (Z en haut :
    Y et Z échangés, comme Unreal quand il déplie un cubemap en .hdr). Il est deviné à la lecture : on compare la luminance
    médiane du haut et du bas de la sphère (au-delà de 20° de l'horizon) en Y puis en Z en haut. Le choix reste modifiable
    dans la feuille d'import. Un DDS cubemap ou flottant est lu opaque : Unreal range dans l'alpha de ses captures l'inverse
    de l'opacité.
- Sources d'import : fichier (sélection multiple pour six faces), Photos, presse-papiers, glisser-déposer sur la toile.

### Forme, grain et pinceaux importés (phase 7, lot C)

- **Pointe** (`DabTip`, facultative dans `SphericalDab` : sans elle, le dab rond est inchangé) :
  - **forme** (`BrushTexture`, niveaux de gris, blanc = peinture) étendue sur le carré [-r, r]² du plan tangent azimutal équidistant, donc sans distorsion sur la sphère ;
  - rotation par rapport à l'est local, fixe ou qui **suit le trait** : l'angle du trait est la direction depuis le dab précédent dans le plan tangent ; chaque copie de symétrie a le sien ;
  - la portée passe à r·√2 (coins du carré) ;
  - **grain fixé à la sphère** : projection triplanaire de la direction (poids |d|⁴), donc sans couture ni pôle ; échelle angulaire et profondeur réglables.
- `DabEvaluator` (CPU) est la référence. Le kernel `stampDab` fait le même calcul avec deux textures r32Float (forme bornée, grain répété) et un cache de 16 textures par `BrushTexture`. Le chemin CPU (sélection, masque) gère aussi forme et grain.
- **Fichiers** (`BrushFiles.swift`) :
  - `.prbrush` natif : JSON, textures en octets ; bibliothèque dans Documents/Pinceaux ;
  - **Procreate** `.brush` / `.brushset` : lecteur ZIP minimal (stocké et deflate, pas de ZIP64). Pour chaque `Brush.archive` (plist NSKeyedArchiver), on prend l'objet qui porte le plus de clés connues, on lit les nombres, et le nom passe par sa référence (UID lu dans la description). `Shape.png` et `Grain.png` deviennent forme et grain ;
  - clés reprises : maxSize/paintSize, minSize, maxOpacity/paintOpacity, plotSpacing (fraction du diamètre → du rayon), dynamicsPressureSize/Opacity, shapeRotation, shapeOrientation, textureScale/grainScale, textureDepth/grainDepth, hardness ;
  - toutes les autres clés sont listées comme ignorées dans le compte rendu d'import. Les noms de clés viennent de la rétro-ingénierie communautaire, **non vérifiés sur de vrais fichiers** ;
  - **image PNG** (ou autre) comme forme ou grain : luminance encodée, ou alpha si l'image a de la transparence, recadrée en carré ≤ 512, avec inversion au choix.
- Non gérés : `.abr` (D9). Le reste (variations, vitesse, inclinaison, pinceau double, rendu) est arrivé ensuite : voir ci-dessous et `docs/QUALITE-PINCEAUX.md`.

### Trait : masque, couleur, anticipation (2026-10-31 → 11-02)

- Pinceau et gomme accumulent leurs dabs dans un **masque de trait** (`StrokeMask` sur CPU, `stampMask` sur GPU), puis chaque tuile touchée est recalculée depuis sa copie d'avant le trait (`applyStroke`).
- **Pinceau à couleur variable** (`BrushSettings.varyingColor` : dynamique de couleur ou mélange humide) : une texture de couleur par texel en plus (`stampMaskColor`, `StrokeMask.depositColor`).
- **Dynamique de couleur** (`ColorDynamics`) et **mélange humide** (`WetMixer`) changent la couleur de chaque dab sur le CPU, avant l'envoi au GPU. Le mélange lit le calque CPU d'avant le trait (`LayerSampler`).
- **Apple Pencil** : azimut (angle relu dans le plan tangent de chaque copie de symétrie), rondeur, bavure et dégradé dans `BrushSettings.dab`.
- **Anticipation** : `StackCanvas.setPrediction` ; à chaque image : effacer l'anticipation (`revertPrediction`), poser les dabs réels, reposer l'anticipation (`encodePrediction`, dans une copie du masque). La session calcule les dabs prédits sur des copies de l'état du trait (courbes, tirages, distance, réserves), restaurées ensuite.

### Timelapse (phase 7, lot C)

- Après chaque opération (et chaque annulation), `refreshHistory` demande une capture. À l'image suivante, le rendu attend la fin du GPU puis dessine hors écran la vue dépliée entière en 1024 × 512, avec l'exposition et la courbe de l'écran. `TimelapseRecorder` l'encode en JPEG sur une file série.
- Les images sont dans `Caches/Timelapse/courant`, copiées dans `<projet>.prrange/timelapse/` à l'enregistrement et rechargées à l'ouverture.
- **Export H.265** (`TimelapseExporter`, AVAssetWriter, .mp4, 30 i/s) :
  - vue dépliée, ou sphère qui tourne : reprojection rectiligne CPU, n tours, champ réglable ;
  - chaque capture est répétée pour atteindre une durée minimale, et la dernière est tenue 1 s.

### Projets dans l'app

- `Documents/Projets/<nom>.prrange` (format `ProjectPackage`) et `Documents/Exports/`. Les deux sont visibles dans l'app Fichiers (`UIFileSharingEnabled`), et l'export propose aussi la feuille de partage.
- Ouvrir un projet remplace le calque, recrée sa texture GPU et vide l'historique. L'historique ne survit pas à la fermeture : c'est voulu pour le MVP.

## Calques (phase 4)

### Modes et composition (PRCore)

- **`BlendMode`** : les 26 modes, avec les formules séparables et non séparables (Lum, ClipColor, SetSat) du W3C Compositing Level 1. Les codes du shader suivent l'ordre de `allCases`, et un test vérifie qu'ils correspondent.
- **Valeurs > 1** :
  - modes **non bornés** (Normal, Produit, Obscurcir, Éclaircir, Densité linéaire +, Ajout, Soustraction, Division, Différence, Couleur plus foncée et plus claire) : les valeurs passent telles quelles. Le résultat est seulement borné à 0 et au-dessus, et la Division est plafonnée à 65 504 ;
  - modes **bornés** (tous les autres) : les deux couleurs sont écrêtées à [0, 1] avant le calcul.
- **`Compositing.composite`** : on calcule `Cs' = (1 − αb)·s + αb·B(b, s)`, puis un source-over prémultiplié, dans l'espace de fusion (D4). Le Normal perceptuel est identique au pinceau (testé).

### Pile (`LayerStack`, PRStorage)

- C'est une liste plate de `StackItem`, de bas en haut. Les enfants d'un groupe sont **juste sous lui**, contigus. Un `StackItem` est une valeur qui référence les `TiledLayer` : une copie de la liste fait donc un instantané de structure peu coûteux.
- Chaque élément a : opacité, visibilité, mode, **verrou alpha** (pour le pinceau), **écrêtage**, **masque** (un `TiledLayer`, canal rouge : blanc visible, noir caché ; créé blanc uniforme, donc presque gratuit) et groupe parent.
- Opérations :
  - ajouter au-dessus de l'élément actif, dupliquer, supprimer (un groupe emporte ses enfants, le dernier calque est refusé) ;
  - monter et descendre parmi les frères, avec les enfants ;
  - grouper avec l'élément de dessous, dégrouper, ajouter ou supprimer un masque ;
  - **fusionner vers le bas** (bake du mode, de l'opacité, du masque et de l'écrêtage dans le calque du dessous) et **aplatir**.
- **Plafond de 50 calques.** Le nombre **garanti** vient de `MemoryBudget` avec `os_proc_available_memory`, et le panneau le compare au nombre de calques.

### Historique de structure

- `HistoryEntry` porte des deltas de tuiles (un calque) **et/ou** un couple de structures (avant, après). La cible est `HistoryTarget`, c'est-à-dire la pile.
- Annuler restaure les pixels puis la structure ; rétablir fait l'inverse. Ainsi, une fusion annulée restaure le calque du dessous **et** fait réapparaître celui du dessus.
- Les changements de propriétés (mode, visibilité, verrou, écrêtage) sont des entrées de structure. Un glissé du curseur d'opacité donne **une seule** entrée.

### Compositeur CPU (`LayerCompositor`)

- Il compose une tuile à la fois. Pour chaque élément :
  - un groupe est composé à part, sur transparent, puis fondu avec son mode : pas de mode « transfert » pour l'instant ;
  - le masque multiplie l'alpha de la source ;
  - un élément écrêté est multiplié par l'alpha de la dernière base non écrêtée (masque compris, opacité non comprise) ; si la base est masquée, il l'est aussi.
- Une tuile vide d'un calque est sautée, ce qui garde le coût proportionnel à ce qui est peint.
- Ce compositeur sert à l'export, aux caches d'affichage, à la fusion, à la pipette et de référence pour tester le GPU.

### Affichage et peinture (`StackCanvas`, PREngine)

- **Chemin GPU séparé** : le calque actif est à la racine, sans masque ni écrêtage, et rien n'est visible au-dessus (ou seulement du Normal, pendant un aperçu du calque seul demandé par `requestSeparateDisplay` : opacité, mode, rotation).
  - Trois textures : *dessous* (papier + racine sous l'actif, composé CPU), *actif* (peint par le kernel du pinceau, verrou alpha compris) et *dessus* (composé sur transparent).
  - Le shader calcule `dessus ⊕Normal (actif ⊕mode,opacité dessous)`. C'est exact parce que le Normal est associatif dans notre représentation : chaque étape ré-encode la couleur droite.
  - Testé contre le compositeur CPU pour les **26 modes** et les deux espaces.
  - Changer l'opacité ou le mode du calque actif ne change qu'un uniforme.
- **Chemin GPU composé** (`composesAbove`) : des calques simples (ni groupe, ni masque, ni écrêtage), Normal compris, au-dessus du calque actif. Le pinceau GPU peint toujours l'actif ; la texture *dessus* reçoit l'image finale `dessus ⊕modes (actif ⊕mode dessous)`, recomposée sur le GPU sous les seules tuiles touchées (`GPUCompositor.composeFinal`), et l'affichage ne montre qu'elle. Testé contre le compositeur CPU pour chaque mode, avant et après un trait, et sur 30 calques en 26 modes (`ManyLayersTests`).
  - **Tuiles d'une seule couleur** (fond rempli) : un tampon d'un pixel lu à l'indice 0 (`StackEntry.uniform`), au lieu de 512 Ko décodés et recopiés par tuile.
  - **Une passe par tuile** (`composeStack`) : chaque fil part de sa couleur de départ (une valeur, la cible, ou *dessous* ⊕ actif) et fond dans l'ordre les tuiles de tous les calques présents sous la tuile, jusqu'à 28 tampons liés par passe (indices 2 à 29, choisis par un `switch` uniforme), la couleur restant en registres ; une seconde passe au-delà de 28 calques. Les tuiles sont indépendantes : encodeur concurrent. Avant, une passe par calque relisait et réécrivait la cible 30 fois, avec une barrière entre chaque.
  - **Changer de calque ne recompose rien** : la `Signature` de la pile (identité, version par tuile et propriétés de chaque élément, fond, espace de mélange ; pas le calque actif) dit si l'image montrée reste juste. Elle est gardée dans *dessus* (copiée depuis *dessous* au sortir du chemin CPU, ou aplatie par `flattenSeparate` au sortir du chemin séparé). Le cache *dessous* du nouveau calque actif est refait tuile par tuile (`belowStale`), à la demande sous les tuiles à composer et au repos (24 tuiles et 6 ms CPU par image au plus, par paquets de 2). La texture *actif* n'est renvoyée que si le calque ou sa version ont changé (`activeUpload`, tenu à jour après un trait et après l'envoi des tuiles en attente).
  - Elle est alors remplie sur le GPU (`GPUCompositor.encodeLayerUpload`) : les tuiles peintes sont copiées depuis le cache de tuiles, où elles sont déjà si le calque vient d'être composé ; les tuiles vides ou d'une seule couleur sont remplies par le kernel `fillTiles`. Avant, le processeur recopiait 512 tuiles, soit 256 Mo pour un calque 8K presque vide.
  - Quand l'image montrée est gardée, ce travail, comme l'aplatissement de l'image gardée, est encodé dans le tampon de l'image en cours : même file que l'affichage, donc rien à attendre. Une écriture du processeur ou d'une autre file dans la texture attend d'abord ce tampon (`settleActiveUpload`), presque toujours déjà fini.
  - Le cache de tuiles suit la version de chaque tuile (plus celle du calque entier) : après un trait, seules les tuiles touchées sont à redécoder.
  - **Changement de la pile** (calque caché, déplacé, ajouté, retiré, réglé) : `changedTiles` compare les signatures et ne recompose que les tuiles où un élément changé a du contenu, ou qu'il a réécrites ; toute l'image si le fond, l'espace, un groupe changent, ou si la structure change en présence de groupes ou d'écrêtage. Un calque vide ajouté ne recompose rien. Ces tuiles passent au fil des images (`finalPending`) ; seules celles d'un trait sont faites dans l'image même (`finalDirty`, 64 au plus hors trait). Seul le premier affichage est composé d'un coup.
  - Rien au-dessus du calque actif : l'image gardée reste affichée jusqu'à ce que *dessous* soit prêt, puis l'affichage repasse au chemin séparé (`separateWhenReady`).
- **Chemin GPU général** (`usesProgram`, `CompositionProgram`) : calque actif dans des groupes (même imbriqués), masqué ou écrêté ; groupes, masques ou écrêtage au-dessus. Le programme refait `LayerCompositor` sur le GPU, sous les seules tuiles touchées :
  - tout ce qui ne dépend pas du calque actif est une source fixe : le calque lui-même, ou une copie aplatie une fois sur le CPU (groupe composé, masque appliqué, écrêtage sur une base fixe, frères sous l'actif dans son groupe). Les copies sont gardées tant que leur signature (identité et version des calques, propriétés) ne change pas ;
  - le calque actif et les groupes qui le contiennent sont « vivants » : un accumulateur par niveau de groupe (atlas de 8 × 8 tuiles RGBA16F), leur masque et l'alpha de leur base d'écrêtage en facteur, et un alpha vivant pour les éléments écrêtés sur eux ;
  - kernels `programLoad`, `programClear`, `programLayer`, `programLive`, `programStore` ; référence CPU `LayerCompositor`, testé sur quatre piles (actif masqué, dans un groupe, écrêté, groupes imbriqués), avant et après un trait.
- **Sélection** : le chemin d'affichage ne change pas ; les traits sont posés sur le calque CPU (limités à la sélection), et leurs tuiles renvoyées à la texture *actif* à chaque image.
- **Chemin CPU** sinon (peinture du masque, toile > 8K) : le pinceau CPU peint, et les tuiles touchées sont recomposées entièrement à chaque image dans la texture *dessous*. C'est exact, mais plus lent sur les gros traits.
- **Cache GPU des tuiles de calques** (`GPUCompositor`) : chaque tuile de calque envoyée au GPU (dessous, dessus, image finale) est gardée dans un tampon de 512 Ko avec la version du calque (`TiledLayer.contentVersion`) et réutilisée tant qu'il ne change pas. Peindre sous de nombreux calques de fusion ne recopie plus rien à chaque image ; changer de calque réutilise aussi les tuiles déjà envoyées. Budget : un huitième de la mémoire de l'appareil, entre 256 Mo et 1 Go (1 Go sur un iPad de 8 Go, soit 2 000 tuiles) ; tuiles les plus anciennes libérées au-delà, jamais celles de la passe en cours. Vidé, avec les textures de travail du trait, à l'alerte mémoire du système (`releaseMemory`).
- **Mémoire des calques** : après chaque trait, si moins d'1 Go est disponible, les tuiles en clair des autres calques sont recompressées en LZFSE, en parallèle (`TiledLayer.compact`, sans perte) ; de même à l'alerte mémoire.
- **Vignettes des calques** : refaites seulement pour le calque modifié (même objet, même version de contenu), tuiles compressées décodées en parallèle par paquets de 32.
- **Enregistrement incrémental par tuile** : chaque tuile stockée porte la version de sa dernière écriture (`TiledLayer.tileVersions`). Un calque déjà enregistré dans le paquet est recopié (clone APFS), puis seules ses tuiles réécrites depuis sont réécrites ou supprimées : un trait ne coûte plus la réécriture de tout son calque.
- **Sauvegarde automatique en arrière-plan** : l'enregistrement est coupé en deux.
  - `ProjectPackage.snapshot`, sur le fil principal : relève le manifeste et le contenu des tuiles, sans compression ni écriture (des valeurs partagées, que la peinture qui suit ne modifie pas).
  - `ProjectPackage.write`, en arrière-plan : compresse les tuiles changées, écrit le paquet et rend les tuiles compressées aux calques (`Written.adopt`).
  - Les écritures passent l'une après l'autre (`ProjectSaveQueue`). Enregistrer, ouvrir, renommer, dupliquer, supprimer, écrire la vignette et passer en arrière-plan attendent d'abord celle en cours. Les versions de l'enregistrement précédent sont lues au moment d'écrire.
  - Seule la sauvegarde automatique d'un projet déjà enregistré sous ce nom passe en arrière-plan. Les autres enregistrements restent immédiats.
- **Mipmaps partielles** (`MipmapUpdater`) : seules les mipmaps des tuiles modifiées sont recalculées (moyenne 2 × 2 niveau par niveau), au lieu de toute la texture 8K à chaque image ; au-delà de 192 tuiles, `generateMipmaps`. Référence CPU `MipmapUpdater.downsample`, testée contre le GPU.
- Mémoire GPU à 8K : trois textures RGBA16F avec mipmaps, soit environ 1,1 Go.
- **Zoom au pixel près** : le zoom va jusqu'à 12 pixels de la toile sur la hauteur de l'écran (`ViewState.fovLimits`, `unfoldedSpanLimits`, selon `canvasWidth`). Dès qu'un pixel de la toile couvre plus d'un pixel de l'écran, le shader lit en bicubique (`sampleBicubic`, Catmull-Rom en 5 lectures bilinéaires, dépassements bornés) : bords lisses et nets, ni carrés ni flou (2026-12-19, test `testCloseZoomIsSmoothWithoutSteps`). Le filtrage au plus proche (`Filtering.nearest`, tests au pixel près) garde la lecture simple (drapeau `smoothFilter`, tampon 1 du fragment).

## Outils sphériques (phase 5)

Méthode validée au point de contrôle :
1. **Déformations** (rotation de la sphère, et plus tard transformation et liquify) par **mapping inverse** : chaque texel calcule sa direction, la ramène dans la source et y lit la valeur bilinéaire (longitude bouclée, latitude bornée). Chaque application coûte un rééchantillonnage.
2. **Outils locaux** (doigt, clonage) dans l'empreinte sphérique du dab, comme le pinceau.
3. **Propagation** (remplissage, sélection automatique) sur la grille, avec la couture et les pôles connectés.
4. **Formes** (symétries, dégradés, plus tard sélections et QuickShape) définies sur la sphère : plans miroirs, grands cercles, calottes.

### Lot A (fait)

- **Symétrie** (`SymmetrySettings`) : miroir gauche/droite (plan vertical contenant l'axe de la vue au moment de l'activation), miroir haut/bas (horizon), quadrants, radiale à n copies autour de la verticale, kaléidoscope. Chaque dab est dupliqué, pour le pinceau, la gomme et le doigt.
- **Guides** (shader) : grille de latitudes et longitudes tous les 10, 15, 30 ou 45°, horizon renforcé, lignes antialiasées d'un pixel quel que soit le zoom. Ils sont liés au repère du monde et ne tournent pas avec l'aperçu de rotation.
- **Rotation de la sphère** :
  - aperçu immédiat : le shader tourne la lecture (`contentRot`), pas les pixels ;
  - « Appliquer » fait tourner tous les calques et masques avec `WarpEngine` (kernel GPU, testé contre `TiledLayer.rotateContent`), en une seule entrée d'historique (`HistoryEntry.otherLayers`).
- **Remplissage** (`floodFill`) :
  - par segments horizontaux, sur la couleur encodée et l'alpha du calque cible, avec un seuil ;
  - bouclage sur la couture, passage par le pôle (même rangée, longitude opposée) ;
  - composé en Normal avec l'opacité du pinceau ;
  - zone décidée tuile par tuile en parallèle, puis par travées ; pixels transparents ou égaux à celui de départ comparés sans calcul ; tuiles réencodées en parallèle, états d'avant compressés en parallèle.
- **Dégradé** (`SphericalGradient`) : linéaire le long du grand cercle de A vers B, ou radial (angle depuis A). Il va de la couleur courante au transparent. Il est calculé sur le GPU (`FilterEngine.runGradient`, kernel `sphereGradient`) à partir d’une copie du calque : de GPU à GPU depuis la texture du calque actif quand elle le tient exactement, sinon depuis le cache de tuiles du GPU. Le résultat est relu dans le calque (une rangée de tuiles à la fois, lue et triée en parallèle, états d’avant compressés en parallèle) puis, sans sélection, recopié tel quel dans la texture du calque actif par le GPU (rien à renvoyer depuis le processeur) ; la référence CPU (`TiledLayer.applyGradient`, en parallèle par rangée de tuiles) sert de secours et de comparaison.
- **Doigt** (`smudge`) : chaque texel du dab reçoit la couleur lue au point correspondant du dab précédent (rotation qui amène le centre précédent sur le centre courant), mélangée selon la force.
- **Clonage** (`clone`) :
  - une première touche définit la source ;
  - le trait recopie à travers la rotation qui amène son point de départ sur la source ;
  - la lecture se fait dans un instantané pris au début du trait.
- Le **doigt** a son kernel GPU (`BrushEngine.encodeSmudge`, kernel `smudgeDab`, référence CPU `TiledLayer.smudge`, testé GPU contre CPU) : pour chaque dab, les tuiles du dab et de la zone source sont recopiées dans un instantané (la copie d'avant le trait, réutilisée), puis chaque texel mélange sa couleur avec celle lue à travers la rotation vers le dab précédent (bilinéaire, flou à 7 points). Le trait est relu dans le calque au lever, comme le pinceau. Hors chemin GPU (sélection, masque…), `StackCanvas.smudge` retombe sur la référence CPU.
- Le clonage, liquéfier et l'effet modifient le **calque CPU** (`StackCanvas.forceCPU`, puis `edit`), car ils lisent les pixels pendant le trait. Ils ne changent plus de chemin d'affichage : sur le chemin GPU, les tuiles touchées sont renvoyées à la texture du calque actif à chaque image, copiées par le GPU depuis son cache (comme hors trait), et non plus écrites par le processeur. Chaque dab est calculé par bandes de rangées sur tous les cœurs (lecteurs copiés, tuiles décodées d'avance). Les dabs d'un même événement (clonage, effet, déformer) sont posés l'un après l'autre sur une copie décodée des tuiles (`clone(_ dabs:)`, `liquify(_ steps:)`) : chaque tuile touchée est décodée puis réencodée une fois par événement, et non une fois par dab. Copier un calque (`duplicate`, instantané du clonage) reprend ses tuiles telles quelles, sans rien compresser.
- **Premier trait** : le masque, l'original et la couleur du trait (ceux que crée le premier trait d'un pinceau à médium : aquarelle, huile, acrylique) sont créés dès que la toile est au repos pour la première fois, puis touchées une fois sur le GPU, 16 tuiles par image (copie de zéros dans le tampon de l'image, `StackCanvas.startWarmUp` et `encodeWarmUp`). Le premier trait ne paie plus leur mise en place. Un trait commencé avant la fin arrête la préparation : ses zéros ne tombent jamais sur un trait ni sur un lavis gardé. Sur la CI, la première image du premier trait passe de 500 à 1 200 ms à 21 ms (pinceau rond) ; avec les cinq textures du trait (1,3 Go à 8K), la machine de la CI (7 Go) manquait de mémoire et le gain disparaissait. Non vérifié sur l'iPad.
- **Fin du trait** : les tuiles du trait sont copiées par le GPU dans un tampon partagé, à la suite des derniers dabs, puis rangées dans le calque (lire la texture depuis le processeur la détuilait pixel par pixel). Ce sont les textures que le premier trait aurait créées : pas plus de mémoire, seulement plus tôt.
- **Filtres** : la copie de départ d'un filtre vient de la texture du calque actif quand elle le tient (copie de GPU à GPU) ; à l'abandon, l'original revient dans la texture par le GPU ; appliqué sans sélection, rien n'est renvoyé (la texture montre déjà le résultat).

### Lot B (fait)

- **Sélection** (`SelectionMask`) :
  - c'est un calque tuilé de valeurs dans [0, 1] : rien de sélectionné ne coûte rien, une tuile entièrement sélectionnée ne coûte qu'un pixel ;
  - ses changements s'enregistrent dans l'historique comme ceux d'un calque (`SessionHistoryTarget`).
- **Formes** (rectangle, ellipse) : tracées à l'écran en NDC, puis évaluées sur la sphère en projetant chaque direction dans la vue du tracé (`ProjectionParameters.ndc(of:)`, inverse exact de la projection). On sélectionne ce qu'on voit, quelle que soit la vue (sphère, fenêtre plane ou dépliée). Rien n'est sélectionné derrière la caméra.
- **Lasso** (main levée, 2026-12-20) : ses points sont sur la sphère et il reste ouvert entre deux touchers, on peut tourner la vue pendant qu'on le trace. Le côté entre deux touchers est droit à l'écran si ses deux bouts sont visibles, sinon un arc de grand cercle. Fermé, il est rempli sur la sphère (`PRCore/SphericalLasso.swift`) : axe choisi d'abord parmi ceux dont le tracé fait le tour en revenant (bande), puis ceux dont il ne fait pas le tour, puis les boucles autour d'un pôle, et à rang égal celui dont les pôles sont le plus loin du tracé (au moins 15°), tracé déroulé en longitude continue et latitude autour de cet axe, polygone pair-impair (une bande qui fait le tour revient à sa longitude de départ : 2π de large) ; s'il tourne autour d'un pôle, fermeture par le pôle de la plus petite zone. `SelectionMask.apply(_: SphericalLasso, mode:)` ne teste qu'une fois les tuiles loin du contour. Annuler pendant le tracé retire son dernier morceau (`CanvasSession.undoLassoPiece`) ; rétablir le remet.
- **Automatique** : propagation sur le calque cible, avec un seuil, la couture et les pôles (même code que le remplissage).
- **Combinaison** : remplacer, ajouter (max) ou retirer (min avec 1 − nouveau). Il y a aussi inverser, tout sélectionner, désélectionner.
- **Adoucir** : trois passes de flou boîte séparables. Le rayon horizontal vaut r / cos(latitude), pour que le rayon reste constant en angle sur la sphère.
- **Effet sur les outils** :
  - pinceau et gomme : la couverture du dab est multipliée par la sélection ;
  - doigt, clonage, remplissage, dégradé : l'opération est contrainte après coup, chaque pixel revenant vers son état d'avant en proportion de ce qui n'est pas sélectionné (`constrainCurrentOperation`) ;
  - avec une sélection, la peinture passe par le chemin CPU.
- **Affichage** : hors sélection, l'image est assombrie (texture de sélection à 4K au plus).
- **Transformer** (`SphericalTransform`) :
  - échelle (uniforme ou X/Y) et rotation dans le plan tangent au centre de la sélection, puis déplacement (rotation de la sphère vers le point sous le doigt) ;
  - aperçu du contenu flottant dans le shader, par la même transformation inverse ;
  - l'application se fait par mapping inverse : le contenu sélectionné est retiré, transformé et reposé par-dessus le reste, et la sélection suit ;
  - une seule entrée d'historique, pour le calque et la sélection ;
  - sans sélection, tout le calque est transformé ;
  - limite : pendant l'aperçu, le contenu reste aussi visible à sa place d'origine jusqu'à « Appliquer ».

### Lot C (fait)

- **Liquify** (`TiledLayer.liquify`) :
  - quatre modes : pousser (rotation qui ramène vers le dab précédent), tourbillon (rotation autour du centre), pincer et gonfler (échelle dans le plan tangent) ;
  - le déplacement est pondéré par la couverture du dab, dureté comprise : il s'annule au bord, sans couture ;
  - il lit l'état courant, donc les déformations s'accumulent le long du trait ;
  - chemin CPU, symétrie prise en compte ;
  - limite : tourbillon et pincement n'agissent que quand le doigt bouge, pas en continu à l'arrêt.
- **QuickShape** :
  - un trait de pinceau ou de gomme suivi d'un arrêt de 0,6 s est reconnu comme un **arc de grand cercle** (écart au grand cercle des extrémités inférieur à 12 % de la corde) ou un **petit cercle** (trait fermé, rayon constant à 24 % près) ;
  - le trait à main levée est alors annulé et la forme propre repeinte dans le même trait ;
  - pas d'ellipse ni de polygone pour l'instant, et la forme ne se modifie pas après coup.
- **Texte** :
  - rendu UIKit (police système grasse, couleur courante), puis converti en linéaire prémultiplié ;
  - posé par `placeImage` comme une photo tenue face à la direction regardée (projection rectiligne, largeur angulaire réglable), sur un **nouveau calque** ;
  - une seule entrée d'historique (structure + pixels) ;
  - le texte est rastérisé : il ne se modifie plus comme un texte.
  - `placeImage` servira aussi à l'import d'une image plate (mode B de la section 15, phase 7).
- **Distorsion** (`SphericalDistort`) :
  - quatre poignées sur le plan gnomonique au centre de la sélection ;
  - une **homographie** envoie le carré d'origine sur le quadrilatère tiré ;
  - c'est exact pour une rotation de la sphère, qui agit comme une homographie de ce plan ;
  - les droites (grands cercles) restent droites ;
  - aperçu dans le shader (homographie inverse) ; application par mapping inverse au contenu et à la sélection ;
  - limité à l'hémisphère avant de l'origine ;
  - **pas de déformation par grille** (warp à mailles) : non faite dans ce lot.
- Transformation et distorsion partagent `TiledLayer.applyWarp` et `SelectionMask.warp`.

## Ajustements et filtres (phase 6)

- **Ajustements ponctuels** (`Adjustment`, PRCore), appliqués pixel par pixel :
  - teinte / saturation / luminosité, balance des couleurs (ombres, tons moyens, hautes lumières), courbes, dégradé de couleurs, recoloration d'une teinte ;
  - calcul sur les valeurs encodées (comme Procreate) après dé-prémultiplication ; les modes HSB gardent l'excès HDR (`peak = max(1, max(rgb))`) ;
  - `ToneCurve` : spline monotone de Fritsch–Carlson, domaine jusqu'à 16 pour le HDR, prolongée linéairement au-delà du dernier point ; envoyée au GPU en table de 512 valeurs.
- **Filtres spatiaux** (`SphereFilter`), définis sur la sphère et non sur l'image plate :
  - **flou gaussien** séparable : passe horizontale de σ / cos(latitude) (plafonnée à largeur/6, bouclée sur la couture), passe verticale bornée ; taps à pas entier, 64 au plus ; validé contre un vrai flou sphérique pondéré par l'angle solide (`FilterReference.exactSphericalBlur`) ;
  - **flou de mouvement** : moyenne le long du grand cercle tangent à une direction (angle par rapport au nord local) ;
  - **bruit** : valeur par cellule d'un réseau 3D sur la direction, donc sans couture ni étirement aux pôles ; même hachage en Swift et en MSL ;
  - **netteté** (masque flou), **bloom** (seuil, flou, ajout), **aberration chromatique** (rouge et bleu mis à l'échelle autour d'une direction dans le plan gnomonique).
- **Moteur** (`FilterEngine`, PREngine) : un noyau MSL par filtre ; chaque noyau a sa référence CPU (`Adjustment.apply`, `FilterReference`).
- **Aperçu en direct** (`StackCanvas.beginFilter` / `previewFilter` / `endFilter`) : sur le chemin rapide, le résultat est écrit dans la texture du calque actif ; annuler renvoie les tuiles du calque, appliquer relit la texture dans le calque (limité à la sélection) en une entrée d'historique.
- **Pinceau d'effet** : « Peindre l'effet » garde le résultat comme source et passe sur le pinceau de clonage à rotation nulle ; on peint l'effet là où on veut.
- Limites : pas de trame, glitch ni flou de perspective ; sur le chemin CPU (sélection, masque, groupe), l'aperçu n'est pas en direct.

## Galerie, sauvegarde, préférences, bibliothèque (phase 9)

- **Galerie** (`ProjectLibrary`, PRStorage ; `GallerySheet`) : projets `Documents/Projets/*.prrange` en grille avec vignette (`vignette.jpg` dans le paquet = dernière capture de la vue dépliée), ouvrir, dupliquer (« Nom copie »), renommer, supprimer avec confirmation. Noms uniques numérotés (`Nom 2`).
- **Instantanés** : `Nom.instantanes/<instantané>.prrange` à côté du projet (l'enregistrement remplace le paquet entier, ils ne peuvent pas être dedans) ; ils suivent duplication, renommage et suppression. Revenir à un instantané remplace la toile et vide l'historique, le projet garde son nom.
- **Sauvegarde automatique** : chaque opération (`refreshHistory`) relance un délai de 30 s ; à l'échéance, enregistrement silencieux sauf pendant un trait, un export, un filtre, une transformation ou une distorsion (on reprogramme). Enregistrement immédiat au passage en arrière-plan (`beginBackgroundTask`). Un projet jamais enregistré reçoit un nom unique au premier enregistrement ; changer le nom du projet renomme son fichier.
- **Récupération après crash** : le dernier projet ouvert ou enregistré (UserDefaults) est rouvert au lancement ; on perd au plus les 30 s précédant le plantage. L'enregistrement réécrit tout le projet sur le fil principal : à mesurer en 8K sur l'iPad (sauvegarde incrémentale par tuiles sales si c'est trop lent).
- **Préférences** (`Preferences`, PRCore, JSON dans UserDefaults, décodage tolérant champ par champ) : thème sombre / clair / système, mode gaucher (curseurs à droite), courbe de pression p^γ appliquée à l'entrée du trait, gestes remappables (double tap 2 et 3 doigts, tap 4 doigts : annuler, rétablir, masquer l'interface, déplier, rien ; maintien 2 doigts et pipette activables), fusion, courbe d'affichage au lancement, taille des nouveaux projets, plafond d'historique. Pas d'EDR (écran SDR) ni de profil P3 (couleurs en sRGB).
- **Interface masquable** : tap à 4 doigts par défaut.
- **Pinceaux et tampons intégrés** (`BuiltInBrushes`, PRCore) : formes et grains calculés (bruit de valeur périodique, fbm, formes analytiques), déterministes, générés au premier accès. Nuages (cumulus, stratus, cirrus), ciel nocturne (étoiles, étoile seule), atmosphère (brume, rayons, étincelles, craie), végétation (feuillage, herbe), tampons (soleil, lune, collines, pins, bâtiments : espacement 20 = un tampon par toucher). Présentés par catégorie dans la feuille Pinceaux avec vignette de forme. Pas de ciels physiques ni de studios d'éclairage (choix de Paul), pas de favoris.

## Lumière et HDRI pour la 3D (phase 8)

- **Calques de lumière** : `StackItem.light` (`LightSource`, enregistré dans le projet) ; les pixels du calque sont tirés de la source par `LightRasterizer` (tuiles visées seulement, 4 échantillons par pixel), en Normal et opaques là où la source est pleine (un soleil cache le ciel derrière lui). Régler une lumière recalcule le calque (une entrée d'historique : pixels + structure) ; « Rastériser » en fait un calque ordinaire.
- **Énergie** : avec `constantEnergy`, l'EV est l'éclairement reçu de face (radiance = 2^EV / angle solide) ; agrandir une source adoucit les ombres sans changer l'éclairage. Limite des calques 16 bits : 65 000 (`exceedsHalfFloat`). À l'export flottant avec « Lumières à pleine puissance », le surplus écrêté (`clippedExcess` × couverture × opacité des parents) est rajouté tuile par tuile dans `LayerRowSource`.
- **Ciel physique** : Preetham (turbidité, position du soleil), luminance du zénith = 2^EV, sol lambertien (albédo × éclairement du ciel / π), soleil intégré facultatif.
- **Couleur** : `ColorTemperature` (lieu de Planck de Kim et al., équilibré à 6 500 K = blanc ; relecture par McCamy) ; intensité HDR de la couleur du pinceau (× 2^EV).
- **Aperçu et mesures** : `StackCanvas.environment` rend le panorama affiché en radiances brutes (256 × 128, mipmaps ; uniforme `tParams.y`), d'où `LightingPreview` (chrome par réflexion, diffus par `SphericalHarmonics9`) et `LuminanceStats` (histogramme en EV pondéré par l'angle solide, plage dynamique, part écrêtée, éclairement du sol). La sonde compose sur le CPU la tuile du centre de la vue. Zébrures dans le shader (`tParams.x`, seuil `tParams.z`).

## Animation (phase 10)

- **Données** (`PRCore/Animation.swift`) : `Timeline` (cadence, durée, boucle, plage de lecture), `Track<Value>` de `Keyframe` (image, valeur, courbe `Easing`), valeurs `Interpolable` (Double, SIMD3, `LightSource` dont la longitude passe au plus court), `LightEffect` (scintillement, pulsation, clignotement : écart d'EV déterministe en fonction du temps), `SolarPosition` (NOAA) et `DayCycle` (clés d'un ciel physique sur une journée).
- **Élément animé** (`PRStorage/FrameAnimation.swift`) : `StackItem.animation: ItemAnimation?` — `base` (calque de l'élément), `cels` (image par image : un `TiledLayer` tenu de `start` sur `duration` images), pistes d'opacité, de visibilité, de lacet (degrés) et de lumière, effet de lumière.
- **Évaluation** : `FrameEvaluator.apply(frame:fps:to:)` change le calque **montré** par chaque élément animé (`StackItem.kind`), son opacité, sa visibilité et sa lumière. Les compositeurs CPU et GPU, l'historique et l'export ne savent rien de l'animation. Une copie calculée (lumière rastérisée, rotation) est marquée `displayIsDerived` : peinture refusée. Cache LRU (640 Mo à l'écran) de ces copies, vidé sur alerte mémoire.
- **Source de vérité** : l'animation. Après annuler, rétablir, ouvrir ou changer une clé, la session réapplique l'image courante (`applyFrame`). L'enregistrement (projet v3) écrit `base` et cellules (`LayerStack.sourceTiledLayers`) et `AnimationRecord`, jamais une copie calculée ; la ligne de temps va dans le manifest.
- **Écran** : lecture à l'horloge (`Timeline.frame(startingAt:elapsed:)`, images sautées si le rendu prend du retard) depuis la boucle de rendu ; lumières animées absentes du cache rastérisées en arrière-plan (la plus proche est montrée en attendant) ; pelures d'oignon : `OnionSkin.build` (CPU, en arrière-plan) → `StackCanvas.setOnion` → texture 5 du shader, posée par-dessus la toile avant le contenu flottant (`tParams.w`).
- **Export** (`PRImaging/AnimationExport.swift`) : chaque image est une `evaluatedCopy` (pile indépendante, lumières rastérisées tout de suite) passée à `PanoramaExporter` (séquence `nom_0001.ext`) ou à `AVAssetWriter` (MP4) ; `SphericalMetadata.inject` ajoute la boîte `uuid` Spherical Video V1 à la piste vidéo et corrige `stco`/`co64`.

## Performances (phase 11)

- `PerformanceLog` (PRCore) : fenêtre glissante d'images (intervalle, CPU, GPU arrivé par `addCompletedHandler`), saccades (> 20 ms) avec l'activité en cours et la mémoire, latences d'entrée ; rapport JSON. Rempli à chaque image par `CanvasCoordinator.render(in:)` (`CanvasSession.recordFrame`).
- `AdaptiveQuality` : pendant un geste, 3 images au-delà de 8,3 ms de CPU → `preferredFramesPerSecond = 60` ; 30 images rapides ou la fin du geste → 120.
- Enregistrement incrémental : `TiledLayer.instanceToken` + `contentVersion` notés par `SavedVersions` à chaque enregistrement ; un calque inchangé est recopié (`copyItem`) de l'ancien paquet au lieu d'être réencodé.

## Ce qui manquait face à la concurrence (phase 12)

- **Lumières de studio** (`PRCore/Lighting.swift`) : `LightSource.Kind.ring` (rayon du trou `innerRatio`), softbox en dégradé
  (`gradient`, `intensity(_:)` : 1 en haut, 1 − gradient en bas ; l'énergie constante divise par l'angle solide × (1 − gradient/2)),
  caches noirs (`isBlocker` : radiance nulle, alpha plein). `LightPreset` : préréglages du panneau (bande, dégradé, caches).
  `LightRasterizer` pondère la couverture par `intensity` (calque et surplus de pleine puissance).
- **Extraction du soleil** (`PRStorage/SunExtractor.swift`) : `find` (pic, zone > 20 % du pic dans un cône de 15°, énergie,
  direction, rayon équivalent) puis `remove` (zone et halo remplacés par la moyenne de l'anneau de ciel autour), dans une
  opération du calque ; l'app ajoute un calque de lumière équivalent.
- **Placement par le reflet** : `LightingPreview.reflectedDirection` (même géométrie que `renderSphere`).
- **Aperçu 3D** (`App/ModelPreviewUI.swift`) : SceneKit, `lightingEnvironment` et fond = panorama capturé par
  `StackCanvas.environment` en CGImage flottante 32 bits linéaire ; modèle importé mis à l'échelle, matériaux passés en PBR.
- **Regard au gyroscope** (`App/ImmersiveUI.swift`) : `CMMotionManager` lu à chaque image dans `advance` (mode tiré, sans file).
- **Fusion HDR** (`PRImaging/HDRMerge.swift`) : appelée par l'import quand plusieurs photos sont choisies.
- **Pipette au doigt** (`App/EyedropperUI.swift`) : `EyedropperTiles` garde les tuiles composées pendant le geste (6 nouvelles au plus
  par image), la loupe lit 33 × 33 points de l'écran ; pincement, glissé et rotation sont ignorés tant que la loupe est ouverte.
- **Scan de l'environnement** : `App/ScanUI.swift` (`ScanController` suit `ARSession` 30 fois par seconde sur le fil principal,
  `ScanStore` garde les photos en JPEG et les assemble hors de ce fil, `insertScan` les pose sur la toile ; ouvert depuis la
  galerie ou depuis la toile, `openScan` : bulles fermées d'abord, cache de tuiles du GPU rendu, toile non redessinée pendant le scan) ;
  `PRImaging/PanoramaScan.swift` (`ScanPose`, `ScanPhoto`, `PanoramaAccumulator` : aperçu, `ScanCoverage` : ce que le balayage a vu) ;
  `PRImaging/ScanMeter.swift` (exposition automatique : moyenne géométrique de la luminance visée au gris moyen, pas de 0,5 EV
  au plus, rien sous 0,4 EV d'écart, hautes lumières protégées) ;
  `PRImaging/PanoramaAssembler.swift` (fusion des expositions d'une même photo, rendu photo par photo en pleine taille) ;
  `PRImaging/ScanDepth.swift` (profondeur d'une photo : estimation mise à l'échelle par les points d'ARKit, bords francs) ;
  `PRImaging/ScanAnalysis.swift` (sur un panorama de 1024 : relief de chaque photo revu du centre commun, lumière par moindres carrés,
  recalage de chaque photo sur la moyenne des autres, coupes par `MinCut`, teinte de fond commune). Chaque photo est lue deux
  fois (analyse, rendu) pour ne jamais les avoir toutes en mémoire. Le repère d'ARKit
  (Y en haut, la caméra regarde −Z) est celui de l'app ; le cap de départ devient le centre du panorama.
  Depuis le 2026-12-19 : couverture comptée depuis le centre du scan (`ScanCoverage.add(offset:distance:)`, distance médiane
  des points ARKit de la photo, 70 % central du cadre) ; cases d'une photo que ses points n'atteignent pas prises à la distance
  de la pièce avec un doute maximal (elles bouchent les trous sans gagner ailleurs) ; au bord d'un objet, le rendu garde la
  distance que la profondeur fine de la photo confirme (`ScanGrid.edge`, `ScanCamera.expectedInverse`) ; après
  l'assemblage, la part jamais vue est annoncée.
  Depuis le 2026-12-20 : 3 600 points posés sur les murs (à la distance lissée des points ARKit, autour du centre du scan) ;
  un point s'efface quand le cercle de 17° du milieu de l'écran l'a survolé à la bonne vitesse (`ScanCoverage.sweep`) **et**
  qu'une photo gardée le voit (`add`) ; survolé sans photo, il reste en petit point pâle. Trop vite (flou de bougé au-delà
  de 0,15° pendant la pose), un voile flou (`ultraThinMaterial`) couvre la caméra et rien ne s'efface. L'exposition n'est
  plus figée : `ScanMeter` la règle à chaque image une fois la précédente reçue, la balance des blancs et la courbe restent
  figées, chaque photo garde son exposition et les fourchettes (−4 EV, +2 EV) partent de l'exposition du moment.
  Bugs du scan de Paul du 2026-12-20 : au bord d'un objet, le rendu prend l'objet si la profondeur de la photo, là où il
  tombe, le confirme (à la moitié de l'écart objet/fond près, en logarithme), sinon le fond s'il est confirmé, sinon la case
  la plus proche (`PanoramaAssembler.confirmed`) ; le rendu lit la profondeur remise à l'échelle par l'analyse ; une zone
  brûlée de plus de 1 % ajoute une photo à −8 EV, et `merged` prend pour chaque point brûlé la moins sombre qui ne l'est
  pas ; `ScanDepth.separated` regarde 7 × 7 points (au lieu de 5 × 5) pour ne laisser aucun point entre l'objet et le fond.
  Les coupes franches entre photos qui diffèrent (essayées le 2026-12-20) sont retirées : mosaïque de cases de 8 pixels.
  Le recalage se fait sur un panorama de 512. `App/DepthEstimator.swift` fait tourner Depth Anything V2 Small (Core ML, moteur
  neuronal) sur chaque photo pendant le balayage ; le modèle n'est pas dans le dépôt : `scripts/depth-model.sh` le télécharge
  (version et sommes SHA-256 figées) et le compile dans `Models/`. Sans lui, la pièce est une sphère à distance commune choisie parmi six.
  Une case que la photo ne voyait pas vraiment (cachée depuis l'iPad) est marquée `doubt` : les coupes l'évitent.
  Pendant le balayage, `ScanController` mesure la rotation en cours et prévoit le regard 0,2 s plus loin pour choisir les images
  nettes ; il ne bloque plus quand le bras déplace l'iPad. À la fin, les petits trous fermés sont bouchés, les grands vides restent transparents.
- **Aquarelle** : `PRCore/Watercolor.swift` (`SpaceNoise`, bruit 3D sans période ; `WatercolorStyle.deposit`) lit le masque du
  trait comme une couche d'eau ; même calcul dans `waterDeposit` (BrushEngine.swift). Réglages `water…` de `BrushSettings`,
  pinceaux dans `PRCore/WatercolorBrushes.swift`. Le tirage change à chaque trait, le papier est fixé à la sphère.
- **Médiums** (`PRCore/PaintMedia.swift`, 2026-12-18) : aquarelle, huile, acrylique et graphite. `BrushSettings.medium` ;
  un tampon porte `SphericalDab.medium` (`DabMedium` : genre, étalement, force, auréoles, poils `BristleTip`, horloge), un trait
  `StrokeStyle.medium` (`MediumStyle` : épaisseur, mélange au frais, relief, toile ; dureté de mine et grain du papier),
  `clock` et `dryTime`. Références CPU : `MediumStamp.apply` (kernel `stampMedium`) et `StrokeMask.mediumPixel` (branches
  médium d'`applyStroke`) ; `TiledLayer.stamp` aiguille vers `stampMedium`. Détail jamais plus fin que les pixels (2026-12-19) :
  tissage montré en entier à partir de 12 texels par fil, remplacé en dessous de 4 par un grain fin irrégulier
  (`PaintSurface.tooth`, au moins 2,5 texels), touffes de poils d'au moins 2,2 texels. Canaux du masque : aquarelle x = pigment, y = eau,
  z = auréole, w = somme des flux, couleur rgb mélangée par masse (`PigmentMix`, Kubelka-Munk porté de spectral.js), a = masse ;
  peinture x = épaisseur, y = contact, z = crête des poils, w = éclairage du relief ; graphite : masque ordinaire.
  Graphite (2026-12-20) : niveau de la mine 0,92 − pression × (0,5 + 0,4 × tendreté), ton franc à pression ordinaire ; un grain
  qui n'est pas au moins quatre fois plus fin que le rayon du trait (`MediumStyle.lead`, `medium1.x` sur GPU) est atténué
  vers le ton moyen qu'il aurait donné (30 % de grain au moins).
  `PigmentMix.metalSource` est inséré dans la source Metal (`// @PIGMENT_MIX@`).
- **Humidité** : `PRStorage/WetMap.swift` (demi-résolution, instant de séchage par texel), mouillée à la fin de chaque trait d'après
  ses tampons, copiée tuile par tuile dans une texture r32Float (`BrushEngine.makeWetTexture`, `upload`, texture 5 des kernels).
  Ni enregistrée ni annulée : annuler sèche les tuiles, changer de calque sèche tout. `StackCanvas.wetness(at:clock:)`.
  Horloge : secondes depuis l'ouverture de la session (`CanvasSession.canvasClock`).
- **Lavis prolongé** : dans `StackCanvas`, un trait d'aquarelle du même pinceau (`WatercolorStyle.sameWash`) posé avant la fin du
  séchage reprend masque, couleur et original du lavis (`Wash`) ; `penTiles` = tuiles relues en fin de trait, `strokeTiles` =
  tuiles du lavis. L'effilement de fin n'est pas refait sur un trait qui prolonge un lavis.
- **Coulures** : `DripPlanner` (PRCore) ; `CanvasSession.planDrips` / `advanceDrips` les posent pendant 1,4 s après le lever, le trait
  restant ouvert ; `finishDrips` termine tout de suite (nouveau trait, annuler, galerie, arrière-plan).
- **Huile** : `PaintReservoir` par copie de symétrie, salie par la peinture fraîche (`LayerSampler` × humidité) dans `pickPaint`.
- **Pinceaux** : `PRCore/PaintBrushPack.swift` (Huile, Acrylique avec Gouache), graphite dans `DrawingBrushPack.swift` ; Atelier : section « Médium ».
- **Relief et voile** (2026-12-19) : bourrelet de peinture le long des bords du trait, ajouté à la pente des poils dans
  `BristleTip.texel` / `bristleTexel` (lumière du nord-ouest, plus marqué pinceau chargé) ; opacité de la peinture
  `1 − exp(−3,5 × épaisseur)` (mince, elle reste un peu transparente) ; aquarelle : voile pâle et effiloché au-delà d'un bord
  franc (`WatercolorStyle.deposit` / `waterDeposit`, bruit de fibres, 0,22 × force du pigment au plus) ; lavis calmes : marbrures du
  pigment promené réduites à `1 + flow × 0,5 × drift`. Bord des poils net : `BristleTip.edge(radius:pixel:)` (1,5 texel,
  entre 0,02 et 0,14 rayon) passé à `BristleTip.texel(x:y:soft:)` et à `bristleTexel` (même calcul dans `stampMedium`).
- **Latence du Pencil** : `App/LowLatencyInk.swift` (`UIUpdateLink`, iPadOS 18) dessine la vue pendant le trait ; `strokePredicted`
  montre aussi la fin du trait que le lissage retient encore. L'action du lien est ajoutée avant `requiresContinuousUpdates`, sinon UIKit
  arrête l'app. Un fichier témoin, posé pendant le premier trait, coupe la fonction au lancement suivant si l'app s'y est arrêtée.
- **Essai automatique** : `App/SmokeTest.swift` (Debug, argument `-smokeTest`) trace avec chaque pinceau dans un simulateur d'iPad (CI, `scripts/smoke-test.sh`).
- **Formats lus par l'app** : `PRImaging/DDS.swift` et `BlockDecoder.swift` (BC1 à BC7), `Radiance.swift`, PFM ; reconnus au contenu,
  puis convertis en PNG à l'import sur la toile (`ImportConversion.swift`).
- **Exemples** : `PRCore/ExampleScene.swift` (une formule par calque), `PRStorage/ExampleRasterizer.swift` (calques et aperçus).
- **Animation** : pistes `pitch` et `roll` d'`ItemAnimation` (clé de cache `rotate`, `FrameEvaluator.rotatedCopy` en parallèle) ;
  `Timeline.exposure` et `Timeline.camera` (`CameraKey` : azimut, hauteur, champ vertical en degrés) ;
  `CameraProjection.render` (référence CPU de la vue plate) ; `AnimationExporter.exportCameraVideo` et `writeVideo` commun.
- **Langues** : `App/Localizable.xcstrings` (clé = texte français), `App/InfoPlist.xcstrings` ; `tr()` (PRCore) pour les textes
  calculés : libellés `label`, messages, `String(format: tr(…))`, `Text(tr(title))` des composants maison.

## Interface de la toile (2026-12-11)

- `App/ToolDock.swift` : `ToolDock` (barre d'outils), `BrushRail` (bloc du pinceau : jauge, annuler, rétablir, pinceau, gomme),
  `ProjectBar` (« Galerie » et barre du projet, en haut, dessinée par `HangingBarShape`), `DockStyle` (mesures).
  État dans `CanvasSession` : `menuSection`, `dockPanel`, `recentBrushes` ; `closeDockPanels()` au début d'un trait.
- `DockTool` : outils du « + » ; `use(_:)` les ouvre ou les quitte, `isActive(_:)` les allume. Les raccourcis de la barre sont gardés
  dans l'ordre (`dockShortcuts`, préférences de l'app) ; un panneau s'ancre au raccourci, ou au « + » si l'outil n'est pas dans la barre.
- La jauge montre la taille ou l'opacité (`BrushGauge`, gardé dans `brushGauge`). Sa bulle dépend d'un `@GestureState` : elle disparaît aussi quand le système interrompt le geste.
- `App/TopBar.swift` : `ProjectPanel` (contenu des entrées de la barre), barre contextuelle, messages, briques des panneaux.
- Panneaux, tous sur `DockStyle.background`, choix actif en blanc, couleur d'accent `AccentColor` (catalogue d'images) :
  `ColorPanel` (`ColorDrawer` : contenu du tiroir, gardé), `LayersPanel` (`BlendMode.families` : modes par effet),
  `BrushPanel` (jeux et grille), `BrushStudioView` (`StudioGroup` : onglets, `StudioSection` : blocs, `ColumnsLayout` : colonnes),
  `GalleryScreen`, `SelectionToolbar` et `TransformToolbar` (cases `BarCell`, largeur souple : une rangée même en portrait).
