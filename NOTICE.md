# Code d'autres projets

## ProCraft

Le lissage du tracé (`Packages/ProRangeKit/Sources/PRCore/StrokeStabilizer.swift` : filtrage du mouvement, StreamLine,
stabilisation, lissage de la pression), la mesure de la vitesse du trait (`StrokeSpeed`) et la lecture des pinceaux
Photoshop, GIMP et Krita (`Packages/ProRangeKit/Sources/PRImaging/ForeignBrushFiles.swift`) sont portés en Swift depuis
le moteur de ProCraft, `crates/engine/src/stroke.rs`, `abr.rs`, `gbr.rs` et `krita.rs` (commit `b5486737`, 25 novembre 2026) :
<https://github.com/artcraft-android/procraft>.

ProCraft est sous licence MIT ou Apache-2.0, au choix ; nous l'utilisons sous la licence MIT :

```
Copyright (c) 2026 ArtCraft Team and the ProCraft contributors.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

Les bords humides (`StrokeMask.wetEdged`) reprennent la fonction `pooled_over` de ses shaders. Les pinceaux livrés avec l'app
sont les nôtres : ceux de ProCraft ont été retirés le 2026-12-16.

Rien d'autre n'est repris de ProCraft : ni ses icônes, ni son interface.

## bcdec

La lecture des blocs DDS compressés (`Packages/ProRangeKit/Sources/PRImaging/BlockDecoder.swift`, BC1 à BC7) est portée en
Swift depuis bcdec, de Sergii Kudlai : <https://github.com/iOrange/bcdec>. bcdec est sous licence MIT ou Unlicense, au choix ;
nous l'utilisons sous la licence MIT, dont le texte est celui donné plus haut, avec cette notice :

```
Copyright (c) 2022 Sergii Kudlai
```

## spectral.js

Le mélange des couleurs comme des pigments (`Packages/ProRangeKit/Sources/PRCore/PigmentMix.swift` et sa version Metal :
théorie de Kubelka-Munk sur sept courbes de réflectance, tables de réflectance et de l'observateur CIE) est porté en Swift
et en Metal depuis spectral.js, de Ronald van Wijnen : <https://github.com/rvanwijnen/spectral.js>. spectral.js est sous
licence MIT, dont le texte est celui donné plus haut, avec cette notice :

```
Copyright (c) 2025 Ronald van Wijnen
```

## Depth Anything V2 Small

Le scan estime la profondeur de chaque photo avec Depth Anything V2 Small (Lihe Yang, Bingyi Kang, Zilong Huang, Zhen Zhao,
Xiaogang Xu, Jiashi Feng, Hengshuang Zhao), dans la conversion Core ML publiée par Apple :
<https://huggingface.co/apple/coreml-depth-anything-v2-small>. Licence Apache 2.0 : <https://www.apache.org/licenses/LICENSE-2.0>.
Le modèle est livré dans l'app sans modification autre que sa compilation par Core ML ; il n'est pas dans ce dépôt.
