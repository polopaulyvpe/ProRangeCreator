import SwiftUI

/// À propos : version, confidentialité, et les licences du code repris d'autres projets
/// (la licence MIT de ProCraft demande que sa notice accompagne l'app).
struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(marketing) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Version", value: version)
                }
                Section("Confidentialité") {
                    Text("""
                    ProRange Creator ne collecte aucune donnée personnelle, n'utilise ni publicité ni pistage, et n'envoie \
                    rien sur Internet. Tes projets, pinceaux et réglages restent sur ton iPad, dans le dossier de l'app \
                    (visible dans l'app Fichiers). Les photos et fichiers que tu importes ne sont lus que lorsque tu les \
                    choisis. La caméra ne sert que pendant un scan, lancé par toi : ses images sont assemblées sur l'iPad, \
                    puis oubliées ; seul le panorama reste dans ton projet. Une image n'est enregistrée dans Photos que si tu le demandes depuis le menu de partage.
                    """)
                    .font(.callout)
                }
                Section("Licences") {
                    Text(Self.notice + "\n\n" + Self.apache)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Licences et confidentialité")
            .toolbar { Button("Fermer") { dismiss() } }
        }
    }

    /// Texte de la licence Apache 2.0, qui doit accompagner le modèle de profondeur.
    private static let apache = Bundle.main.url(forResource: "Apache-2.0", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    /// Notices des projets dont l'app reprend du code (voir NOTICE.md dans le dépôt).
    static let notice = """
    ProCraft — https://github.com/artcraft-android/procraft
    Le lissage du tracé, la vitesse du trait, la lecture des pinceaux Photoshop, GIMP et Krita, les bords humides, \
    les modes de fusion du grain et du pinceau double sont portés du moteur de ProCraft.

    bcdec — https://github.com/iOrange/bcdec
    La lecture des images DDS compressées (BC1 à BC7) est portée de bcdec. Copyright (c) 2022 Sergii Kudlai. \
    Même licence que ProCraft, ci-dessous.

    spectral.js — https://github.com/rvanwijnen/spectral.js
    Le mélange des couleurs comme des pigments (aquarelle, huile, acrylique) est porté de spectral.js. \
    Copyright (c) 2025 Ronald van Wijnen. Même licence que ProCraft, ci-dessous.

    Depth Anything V2 Small — https://huggingface.co/apple/coreml-depth-anything-v2-small
    Pendant un scan, ce modèle estime sur l'iPad la profondeur des photos. Par Lihe Yang, Bingyi Kang, Zilong Huang, \
    Zhen Zhao, Xiaogang Xu, Jiashi Feng et Hengshuang Zhao, converti pour Core ML par Apple. Licence Apache 2.0, à la fin.

    MIT License

    Copyright (c) 2026 ArtCraft Team and the ProCraft contributors

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated \
    documentation files (the "Software"), to deal in the Software without restriction, including without limitation \
    the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and \
    to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of \
    the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO \
    THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF \
    CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS \
    IN THE SOFTWARE.

    Procreate, Photoshop, GIMP et Krita sont des marques de leurs propriétaires respectifs. ProRange Creator n'est \
    affilié à aucun d'eux : il sait seulement lire leurs fichiers de pinceaux.
    """
}
