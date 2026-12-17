#!/bin/bash
# Télécharge le modèle de profondeur du scan (Depth Anything V2 Small, converti par Apple, Apache 2.0), vérifie chaque fichier,
# puis le compile pour iPadOS dans Models/. Version figée : un fichier changé en ligne fait échouer la CI.
set -euo pipefail
cd "$(dirname "$0")/.."
name=DepthAnythingV2SmallF16P8
base="https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/cfef6f6f2a70783dedc0bfae40cecbc2052285d3/$name.mlpackage"
work=$(mktemp -d)
package="$work/$name.mlpackage"
mkdir -p "$package/Data/com.apple.CoreML/weights" Models
get() { curl -fsSL --retry 5 --retry-delay 5 -o "$package/$1" "$base/$1"; }
get Manifest.json
get Data/com.apple.CoreML/model.mlmodel
get Data/com.apple.CoreML/weights/weight.bin
(cd "$package" && shasum -a 256 -c - <<'SUMS'
da3f4c6a8be93a439b1bc56ba57074c09f270b3d28052d798bc106d1259e5a1d  Data/com.apple.CoreML/model.mlmodel
660a57cf7becfeac080a9bb02a263be59fd57b5c4d17ff8912833bc8b6edae04  Data/com.apple.CoreML/weights/weight.bin
SUMS
)
rm -rf "Models/$name.mlmodelc"
xcrun coremlcompiler compile "$package" Models --platform iOS --deployment-target 17.0
test -f "Models/$name.mlmodelc/coremldata.bin"
ls -la "Models/$name.mlmodelc"
